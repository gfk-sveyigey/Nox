import Foundation

/// Captures route identity at the producer, before asynchronous callbacks can finish.
public enum PageDocumentScript {
    public static let source = #"""
(function () {
  if (window.__noxPageState) return;
  var documentID = String(Date.now()) + ':' + Math.random().toString(36).slice(2);
  var route = 0;
  var last = String(location.href);
  function sync() {
    if (last !== String(location.href)) {
      last = String(location.href);
      route++;
      window.dispatchEvent(new Event('noxdocumentchange'));
    }
  }
  window.__noxInvalidateCapture = function () {
    last = String(location.href);
    route++;
    window.dispatchEvent(new Event('noxdocumentchange'));
    return window.__noxPageState();
  };
  window.__noxPageState = function () {
    sync();
    return { document: documentID, route: String(route), url: String(location.href) };
  };
  ['pushState', 'replaceState'].forEach(function (name) {
    var original = history[name];
    history[name] = function () {
      var result = original.apply(this, arguments);
      sync();
      return result;
    };
  });
  window.addEventListener('popstate', sync);
  window.addEventListener('hashchange', sync);
})();
"""#
}

public struct PageBridgeState: Equatable {
    public let document: String
    public let route: String
    public let url: URL
    public init?(object: Any?) {
        guard let body = object as? [String: Any],
              let document = body["document"] as? String, !document.isEmpty,
              let route = body["route"] as? String,
              let raw = body["url"] as? String, let url = URL(string: raw),
              BrowserOrigin.value(url) != nil else { return nil }
        self.document = document
        self.route = route
        self.url = url
    }
}
