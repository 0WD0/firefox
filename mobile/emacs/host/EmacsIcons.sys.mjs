/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * The icons of pages.  The desktop's LinkHandlerChild finds and loads the
 * icon a page names, and its parent here keeps it in Places with the page,
 * as the desktop's LinkHandlerParent does without its tabs.  The host
 * sends the runtime
 *
 *   Emacs:Places:Icons {urls, size, host} -> [{type, data} or null]
 *       The icon of the page at each of URLS that is nearest SIZE pixels
 *       wide: its MIME TYPE and its DATA in base 64.  With HOST, a page
 *       without one has that of another page at its host and port, as
 *       Chromium's history has its pages.
 *
 * and the runtime sends the host
 *
 *   Emacs:Places:IconsChanged {urls}
 *       The pages at URLS have other icons than they had.
 */

import {
  TYPE_ICO,
  SVG_DATA_URI_PREFIX,
  TRUSTED_FAVICON_SCHEMES,
  blobAsDataURL,
} from "moz-src:///toolkit/modules/FaviconUtils.sys.mjs";

const lazy = {};
ChromeUtils.defineESModuleGetters(lazy, {
  DeferredTask: "resource://gre/modules/DeferredTask.sys.mjs",
  EventDispatcher: "resource://gre/modules/Messaging.sys.mjs",
  PlacesUtils: "resource://gre/modules/PlacesUtils.sys.mjs",
});

// As in LinkHandlerParent.sys.mjs.
async function drawImageOnCanvas(canvas, image) {
  const frame = new VideoFrame(await image.blob.bytes(), {
    timestamp: 0,
    format: image.format,
    codedWidth: image.displayWidth,
    codedHeight: image.displayHeight,
  });
  canvas.width = frame.displayWidth;
  canvas.height = frame.displayHeight;
  canvas.getContext("2d").drawImage(frame, 0, 0);
}

// An ICO file of PNG images, as in LinkHandlerParent.sys.mjs.
function createICO(images) {
  const metadataSize = 6 + 16 * images.length;
  const buffer = new ArrayBuffer(
    metadataSize + images.reduce((size, image) => size + image.byteLength, 0)
  );
  const bytes = new Uint8Array(buffer);
  const view = new DataView(buffer);
  view.setUint16(2, 1, true);
  view.setUint16(4, images.length, true);
  let dataOffset = metadataSize;
  images.forEach((image, i) => {
    const entry = 6 + 16 * i;
    // The width and height are those of the PNG.
    view.setUint16(entry + 4, 1, true);
    view.setUint16(entry + 6, 32, true);
    view.setUint32(entry + 8, image.byteLength, true);
    view.setUint32(entry + 12, dataOffset, true);
    bytes.set(image, dataOffset);
    dataOffset += image.byteLength;
  });
  return buffer;
}

// The page with an icon that one without, at URI, has its icon from, as
// Chromium's FaviconDatabase::FindBestPageURLForHost finds it: one at the
// same host, by HTTP or HTTPS.  Of those, the one used most.
async function pageWithIcon(db, uri) {
  const [row] = await db.executeCached(
    `SELECT h.url FROM moz_places h
     JOIN moz_pages_w_icons p
       ON p.page_url_hash = h.url_hash AND p.page_url = h.url
     WHERE h.rev_host = :rev_host
       AND (substr(h.url, 1, length(:http)) = :http
            OR substr(h.url, 1, length(:https)) = :https)
     ORDER BY h.frecency DESC
     LIMIT 1`,
    {
      rev_host: lazy.PlacesUtils.getReversedHost(uri),
      http: `http://${uri.hostPort}/`,
      https: `https://${uri.hostPort}/`,
    }
  );
  return row && Services.io.newURI(row.getResultByName("url"));
}

export class LinkHandlerParent extends JSWindowActorParent {
  receiveMessage({ name, data }) {
    if (
      name == "Link:SetIcon" &&
      data.canStoreIcon &&
      !this.browsingContext.usePrivateBrowsing
    ) {
      this.#store(data).catch(console.error);
    }
  }

  async #store({ originalURL, expiration, iconURL, images, isRichIcon }) {
    const page = this.manager.documentURI;
    if (images) {
      const canvas = this.browsingContext.top.embedderElement.ownerDocument
        .createElementNS("http://www.w3.org/1999/xhtml", "canvas");
      const pngs = [];
      for (const image of images) {
        await drawImageOnCanvas(canvas, image);
        const blob = await new Promise(resolve => canvas.toBlob(resolve));
        pngs.push(await blob.bytes());
      }
      iconURL = await blobAsDataURL(
        pngs.length > 1
          ? new Blob([createICO(pngs)], { type: TYPE_ICO })
          : new Blob(pngs, { type: "image/png" })
      );
    }
    const icon = Services.io.newURI(iconURL);
    // The child sends decoded images but for what is not to be rasterized.
    if (
      !images &&
      !TRUSTED_FAVICON_SCHEMES.includes(icon.scheme) &&
      !iconURL.startsWith(SVG_DATA_URI_PREFIX)
    ) {
      return;
    }
    await lazy.PlacesUtils.favicons.setFaviconForPage(
      page,
      Services.io.newURI(originalURL),
      icon,
      expiration && lazy.PlacesUtils.toPRTime(expiration),
      isRichIcon
    );
  }
}

export class EmacsIcons {
  QueryInterface = ChromeUtils.generateQI([
    "nsIObserver",
    "nsIGeckoViewEventListener",
  ]);

  observe() {
    lazy.EventDispatcher.instance.registerListener(this, [
      "Emacs:Places:Icons",
    ]);
    // As EmacsPlaces waits to tell of changes.
    const changed = new Set();
    const tell = new lazy.DeferredTask(
      () => {
        lazy.EventDispatcher.instance.sendRequest("Emacs:Places:IconsChanged", {
          urls: [...changed],
        });
        changed.clear();
      },
      500,
      5000
    );
    PlacesObservers.addListener(["favicon-changed"], events => {
      events.forEach(({ url }) => changed.add(url));
      tell.arm();
    });
    ChromeUtils.registerWindowActor("LinkHandler", {
      parent: { esModuleURI: "resource://gre/modules/EmacsIcons.sys.mjs" },
      child: {
        esModuleURI: "resource://gre/actors/LinkHandlerChild.sys.mjs",
        events: {
          DOMHeadElementParsed: {},
          DOMLinkAdded: {},
          DOMLinkChanged: {},
          pageshow: {},
          pagehide: { createActor: false },
        },
      },
      messageManagerGroups: ["browsers"],
      safeForUntrustedWebProcess: true,
    });
  }

  onEvent(event, { urls, size, host }, callback) {
    const iconOf = uri =>
      lazy.PlacesUtils.favicons.getFaviconForPage(uri, size);
    // The icons of hosts, by host and port, for the pages of a host.
    const hosts = new Map();
    const iconOfHost = uri => {
      if (!hosts.has(uri.hostPort)) {
        hosts.set(
          uri.hostPort,
          lazy.PlacesUtils.promiseDBConnection()
            .then(db => pageWithIcon(db, uri))
            .then(page => page && iconOf(page))
        );
      }
      return hosts.get(uri.hostPort);
    };
    Promise.all(
      urls.map(async url => {
        const uri = Services.io.newURI(url);
        const icon =
          (await iconOf(uri)) ??
          (host && ["http", "https"].includes(uri.scheme)
            ? await iconOfHost(uri)
            : null);
        return (
          icon && {
            type: icon.mimeType,
            data: new Uint8Array(icon.rawData).toBase64(),
          }
        );
      })
    ).then(
      answer => callback.onSuccess(answer),
      error => callback.onError(String(error))
    );
  }
}
