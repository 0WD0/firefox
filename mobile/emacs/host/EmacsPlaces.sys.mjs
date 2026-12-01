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
 *   Emacs:Places:History {before, after, limit} -> {visits, after}
 *       The visits before BEFORE, by default all, the latest first, as the
 *       desktop's history sidebar has them: of each page the last of each
 *       day, {url, title, time, count}, COUNT being how often the page was
 *       gone to in all.  They are those since AFTER, or without it those
 *       of as many days back as it takes to have LIMIT visits, whole days;
 *       AFTER in the answer is where they begin, 0 if the history does.
 *       The times are in seconds since the epoch.
 *   Emacs:Places:History {text, limit} -> {visits}
 *       The pages whose address or title has TEXT in it, each with its
 *       last visit, the latest first, at most LIMIT: the sidebar's search.
 *   Emacs:Places:Forget {urls}
 *       Removes the pages at URLS from the history.
 *   Emacs:Places:ForgetVisits {begin, end}
 *       Removes the visits from BEGIN to before END from the history.
 *   Emacs:Places:ForgetSite {url} -> site
 *       Forgets the site of the page at URL, as the desktop's Forget About
 *       This Site does: its history, cookies, cache, permissions and
 *       whatever else is kept of it.  SITE is what was forgotten.
 *   Emacs:Places:Zoom {url} -> zoom
 *       The zoom the site of the page at URL has, a factor, or null for
 *       none: what the desktop keeps of the zoom a page was given, with the
 *       site's other preferences.
 *   Emacs:Places:SetZoom {url, zoom}
 *       Has the site of the page at URL keep ZOOM, or with null none.
 *
 * and is told Emacs:Places:Changed {} soon after the history changed: a
 * visit, a title, pages removed.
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
  DeferredTask: "resource://gre/modules/DeferredTask.sys.mjs",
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

// PlacesQuery's queries, of a span of days and of a search.
const VISITS = `
  SELECT MAX(v.visit_date) AS visited, h.visit_count, h.title, h.url
  FROM moz_historyvisits v
  JOIN moz_places h ON v.place_id = h.id AND h.hidden = 0
  WHERE v.visit_date >= :after AND v.visit_date < :before
  GROUP BY h.url, date(v.visit_date / 1000000, 'unixepoch', 'localtime')
  ORDER BY visited DESC`;

const FOUND = `
  SELECT MAX(v.visit_date) AS visited, h.visit_count, h.title, h.url
  FROM moz_historyvisits v
  JOIN moz_places h ON v.place_id = h.id
  WHERE AUTOCOMPLETE_MATCH(:text, h.url, h.title, NULL, 1, 1, 1, 1,
                           :match, :behavior, NULL)
    AND h.hidden = 0
  GROUP BY h.url
  ORDER BY visited DESC
  LIMIT :limit`;

// The visit LIMIT visits before one.
const NTH = `
  SELECT v.visit_date
  FROM moz_historyvisits v
  JOIN moz_places h ON v.place_id = h.id AND h.hidden = 0
  WHERE v.visit_date < :before
  ORDER BY v.visit_date DESC
  LIMIT 1 OFFSET :limit`;

export class EmacsPlaces {
  QueryInterface = ChromeUtils.generateQI([
    "nsIObserver",
    "nsIGeckoViewEventListener",
  ]);

  observe() {
    lazy.EventDispatcher.instance.registerListener(this, [
      "Emacs:Places:Search",
      "Emacs:Places:History",
      "Emacs:Places:Bookmark",
      "Emacs:Places:Unbookmark",
      "Emacs:Places:Forget",
      "Emacs:Places:ForgetVisits",
      "Emacs:Places:ForgetSite",
      "Emacs:Places:Zoom",
      "Emacs:Places:SetZoom",
    ]);
    // As PlacesQuery waits to tell of changes.
    const changed = new lazy.DeferredTask(
      () =>
        lazy.EventDispatcher.instance.sendRequest("Emacs:Places:Changed", {}),
      500,
      5000
    );
    PlacesObservers.addListener(
      ["page-removed", "page-visited", "history-cleared", "page-title-changed"],
      () => changed.arm()
    );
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
      case "Emacs:Places:History":
        return "text" in data ? this.#find(data) : this.#visits(data);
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
        return history.remove(data.urls);
      case "Emacs:Places:ForgetVisits":
        return history.removeVisitsByFilter({
          beginDate: new Date(data.begin * 1000),
          endDate: new Date(data.end * 1000 - 1),
        });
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

  #visit(row) {
    return {
      url: row.getResultByName("url"),
      title: row.getResultByName("title"),
      time: Math.floor(row.getResultByName("visited") / 1e6),
      count: row.getResultByName("visit_count"),
    };
  }

  async #visits({ before, after, limit }) {
    const database = await lazy.PlacesUtils.promiseDBConnection();
    before = before === undefined ? Number.MAX_SAFE_INTEGER : before * 1e6;
    if (after === undefined) {
      const [nth] = await database.executeCached(NTH, { before, limit });
      after = 0;
      if (nth) {
        const date = new Date(nth.getResultByName("visit_date") / 1000);
        date.setHours(0, 0, 0, 0);
        after = date.getTime() / 1000;
      }
    }
    const rows = await database.executeCached(VISITS, {
      before,
      after: after * 1e6,
    });
    return { visits: rows.map(row => this.#visit(row)), after };
  }

  async #find({ text, limit }) {
    const database = await lazy.PlacesUtils.promiseDBConnection();
    const rows = await database.executeCached(FOUND, {
      text,
      limit,
      match: Ci.mozIPlacesAutoComplete.MATCH_ANYWHERE_UNMODIFIED,
      behavior: Ci.mozIPlacesAutoComplete.BEHAVIOR_HISTORY,
    });
    return { visits: rows.map(row => this.#visit(row)) };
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
