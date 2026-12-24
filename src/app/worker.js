"use strict";
// Phones show a notification only through a service worker. It does nothing else:
// no copies of pages, and no messages from other servers.
self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", (event) => event.waitUntil(self.clients.claim()));
self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  event.waitUntil(self.clients.matchAll({ type: "window" }).then((pages) => {
    if (!pages.length) return self.clients.openWindow("/");
    pages[0].postMessage({ open: event.notification.data });
    return pages[0].focus();
  }));
});
