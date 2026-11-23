/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * The pages the user has been to and the bookmarks, for the host: what the
 * desktop's address bar asks Places.  The host sends the runtime
 *
 *   Emacs:Places:Search {text, limit} -> [{url, title, bookmarked, visited}]
 *       The pages that match TEXT as the address bar has them match, every
 *       word of it at the start of a word of the address, the title or the
 *       tags, the ones the user goes to most and latest first, at most
 *       LIMIT.  TITLE is the bookmark's if the page has one and may be
 *       null; VISITED is the last visit in seconds since the epoch, 0 for
 *       none.
 *   Emacs:Places:Bookmark {url, title}
 *       Bookmarks the page at URL as TITLE, among the other bookmarks; one
 *       that is bookmarked gets the title.
 *   Emacs:Places:Unbookmark {url}
 *       Removes the bookmarks of the page at URL.
 *   Emacs:Places:Forget {url}
 *       Removes the page at URL from the history.
 *   Emacs:Places:ForgetSite {url} -> site
 *       Forgets the site of the page at URL, as the desktop's Forget About
 *       This Site does: its history, cookies, cache, permissions and
 *       whatever else is kept of it.  SITE is what was forgotten. *   Emacs:Places:Zoom {url} -> zoom
 *       The zoom the site of the page at URL has, a factor, or null for
 *       none: what the desktop keeps of the zoom a page was given, with the
 *       site's other preferences.
 *   Emacs:Places:SetZoom {url, zoom}
 *       Has the site of the page at URL keep ZOOM, or with null none.
 */

// The name the desktop gives the zoom a site keeps.
const ZOOM = "browser.content.full-zoom";

const lazy = {};
ChromeUtils.defineLazyGetter(lazy, "ContentPrefService2", () =>
  Cc["@mozilla.org/content-pref/service;1"].getService(
    Ci.nsIContentPrefService2
  )
);
ChromeUtils.defineESModuleGetters(lazy, {
  EventDispatcher: "resource://gre/modules/Messaging.sys.mjs",
  ForgetAboutSite:
    "moz-src:///toolkit/components/forgetaboutsite/ForgetAboutSite.sys.mjs",
  PlacesUtils: "resource://gre/modules/PlacesUtils.sys.mjs",
});

// UrlbarProviderPlaces's query, without the open pages, which the host
// knows.
const SEARCH = `
  SELECT h.url, h.title, h.last_visit_date,
         ( SELECT dateAdded FROM moz_bookmarks WHERE fk = h.id
         ) AS bookmarkDate,
         ( SELECT title FROM moz_bookmarks WHERE fk = h.id AND title NOTNULL
           ORDER BY lastModified DESC LIMIT 1
         ) AS btitle,
         ( SELECT GROUP_CONCAT(t.title ORDER BY t.title)
           FROM moz_bookmarks b
           JOIN moz_bookmarks t ON t.id = +b.parent AND t.parent = :tags
           WHERE b.fk = h.id
         ) AS tags
  FROM moz_places h
  WHERE h.frecency <> 0
    AND CASE WHEN bookmarkDate
      THEN AUTOCOMPLETE_MATCH(:text, h.url, IFNULL(btitle, h.title), tags,
                              h.visit_count, h.typed, 1, 0,
                              :match, :behavior, NULL)
      ELSE AUTOCOMPLETE_MATCH(:text, h.url, h.title, '',
                              h.visit_count, h.typed, 0, 0,
                              :match, :behavior, NULL)
      END
  ORDER BY h.frecency DESC, h.id DESC
  LIMIT :limit`;

export class EmacsPlaces {
  QueryInterface = ChromeUtils.generateQI([
    "nsIObserver",
    "nsIGeckoViewEventListener",
  ]);

  observe() {
    lazy.EventDispatcher.instance.registerListener(this, [
      "Emacs:Places:Search",
      "Emacs:Places:Bookmark",
      "Emacs:Places:Unbookmark",
      "Emacs:Places:Forget",
      "Emacs:Places:ForgetSite",
      "Emacs:Places:Zoom",
      "Emacs:Places:SetZoom",
    ]);
  }

  onEvent(event, data, callback) {
    this.#handle(event, data).then(
      answer => callback.onSuccess(answer),
      error => callback.onError(String(error))
    );
  }

  async #handle(event, data) {
    const { bookmarks, history } = lazy.PlacesUtils;
    switch (event) {
      case "Emacs:Places:Search":
        return this.#search(data);
      case "Emacs:Places:Bookmark": {
        const kept = await this.#bookmarks(data.url);
        if (!kept.length) {
          return bookmarks.insert({
            parentGuid: bookmarks.unfiledGuid,
            url: data.url,
            title: data.title,
          });
        }
        return Promise.all(
          kept.map(guid => bookmarks.update({ guid, title: data.title }))
        );
      }
      case "Emacs:Places:Unbookmark":
        return Promise.all(
          (await this.#bookmarks(data.url)).map(guid => bookmarks.remove(guid))
        );
      case "Emacs:Places:Forget":
        return history.remove(data.url);
      case "Emacs:Places:Zoom":
        return new Promise((resolve, reject) => {
          let zoom = null;
          lazy.ContentPrefService2.getByDomainAndName(data.url, ZOOM, null, {
            handleResult: pref => (zoom = pref.value),
            handleCompletion: () => resolve(zoom),
            handleError: reject,
          });
        });
      case "Emacs:Places:SetZoom":
        return new Promise((resolve, reject) => {
          const done = { handleCompletion: resolve, handleError: reject };
          if (data.zoom === null) {
            lazy.ContentPrefService2.removeByDomainAndName(data.url, ZOOM, null, done);
          } else {
            lazy.ContentPrefService2.set(data.url, ZOOM, data.zoom, null, done);
          }
        });
      case "Emacs:Places:ForgetSite": {
        const { host } = Services.io.newURI(data.url);
        await lazy.ForgetAboutSite.removeDataFromBaseDomain(host);
        return Services.eTLD.getSchemelessSiteFromHost(host);
      }
    }
    return null;
  }

  // The GUIDs of the bookmarks of the page at URL.
  async #bookmarks(url) {
    const guids = [];
    await lazy.PlacesUtils.bookmarks.fetch({ url }, ({ guid }) =>
      guids.push(guid)
    );
    return guids;
  }

  async #search({ text, limit }) {
    const { BEHAVIOR_HISTORY, BEHAVIOR_BOOKMARK, MATCH_BOUNDARY } =
      Ci.mozIPlacesAutoComplete;
    const database = await lazy.PlacesUtils.promiseDBConnection();
    const rows = await database.executeCached(SEARCH, {
      // The addresses are matched without their schemes, as the address
      // bar matches them.
      text: text.replace(/^[a-z][a-z0-9+.-]*:\/\/(?=\S)/i, ""),
      limit,
      tags: lazy.PlacesUtils.tagsFolderId,
      match: MATCH_BOUNDARY,
      behavior: BEHAVIOR_HISTORY | BEHAVIOR_BOOKMARK,
    });
    return rows.map(row => ({
      url: row.getResultByName("url"),
      title: row.getResultByName("btitle") ?? row.getResultByName("title"),
      bookmarked: !!row.getResultByName("bookmarkDate"),
      visited: Math.floor(row.getResultByName("last_visit_date") / 1e6),
    }));
  }
}
