//
//  BrowserPage.swift
//  Nexus Vision v0.5 — navigateur
//
//  Une page web (WKWebView) et ses règles de sécurité :
//   • données des sites dans le magasin fourni par BrowserController (non persistant par défaut) ;
//   • caméra, micro, mouvement refusés aux sites (délégué + coupure immédiate si une capture démarre quand même) ;
//   • fenêtres surgissantes bloquées (un lien « nouvel onglet » s'ouvre dans la même fenêtre) ;
//   • aucun téléchargement de fichier ; liens vers d'autres apps (tel:, mailto:, magasins…) bloqués ;
//   • AUCUN script utilisateur permanent : aucune donnée de l'app (image, objets, transcription, position) n'est
//     injectée. Seuls le clic, le défilement d'un sous-cadre et le texte tapé par l'utilisateur passent par un
//     script ponctuel, exécuté dans un monde JavaScript isolé (`WKContentWorld.defaultClient`, invisible pour la
//     page), et seulement à la suite d'un geste de l'utilisateur.
//

import SwiftUI
import WebKit
import NexusCore

/// Champ de la page touché aux mains : la saisie passe par le bandeau de saisie natif (BrowserTextRelayBar).
struct BrowserEditableInfo: Equatable {
    var label: String
    var value: String
    var isSecure: Bool
    var isMultiline: Bool
}

@MainActor
final class BrowserPage: NSObject, ObservableObject {
    @Published private(set) var title: String = ""
    @Published private(set) var urlString: String?
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var progress: Double = 0
    /// Faux tant qu'aucune page n'a été demandée : la fenêtre affiche la page d'accueil native.
    @Published private(set) var hasContent = false

    let webView: WKWebView
    /// Message court pour l'utilisateur (téléchargement bloqué, fenêtre surgissante…).
    var onNotice: ((String) -> Void)?

    private var observations: [NSKeyValueObservation] = []

    init(configuration: WKWebViewConfiguration) {
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 600), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.keyboardDismissMode = .interactive
        webView.backgroundColor = .black
        observe()
    }

    private func observe() {
        let w = webView
        observations = [
            w.observe(\.title, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { _ = self?.refresh() }
            },
            w.observe(\.url, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { _ = self?.refresh() }
            },
            w.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { _ = self?.refresh() }
            },
            w.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { _ = self?.refresh() }
            },
            w.observe(\.isLoading, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { _ = self?.refresh() }
            },
            w.observe(\.estimatedProgress, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { _ = self?.refresh() }
            },
            // Défense en profondeur : si une capture caméra / micro démarrait malgré le refus, elle est coupée.
            w.observe(\.cameraCaptureState, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { _ = self?.enforceNoCapture() }
            },
            w.observe(\.microphoneCaptureState, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { _ = self?.enforceNoCapture() }
            },
        ]
    }

    private func refresh() {
        let t = webView.title ?? ""
        if title != t { title = t }
        let u = webView.url?.absoluteString
        if urlString != u, u != "about:blank" || urlString == nil { urlString = u }
        if canGoBack != webView.canGoBack { canGoBack = webView.canGoBack }
        if canGoForward != webView.canGoForward { canGoForward = webView.canGoForward }
        if isLoading != webView.isLoading { isLoading = webView.isLoading }
        let p = (webView.estimatedProgress * 20).rounded() / 20
        if progress != p { progress = p }
    }

    private func enforceNoCapture() {
        if webView.cameraCaptureState != .none {
            webView.setCameraCaptureState(.none, completionHandler: nil)
            notice("Caméra refusée aux sites")
        }
        if webView.microphoneCaptureState != .none {
            webView.setMicrophoneCaptureState(.none, completionHandler: nil)
            notice("Micro refusé aux sites")
        }
    }

    private func notice(_ text: String) {
        onNotice?(text)
    }

    // MARK: Navigation

    /// Charge une adresse http(s) déjà résolue (BrowserAddress.resolve).
    func load(_ address: String) {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(),
              BrowserAddress.allowedSchemes.contains(scheme) else {
            notice("Adresse refusée")
            return
        }
        hasContent = true
        urlString = address
        webView.load(URLRequest(url: url))
    }

    /// Page locale (démo, sans réseau).
    func loadLocalHTML(_ html: String) {
        hasContent = true
        webView.loadHTMLString(html, baseURL: nil)
    }

    func goBack() { if webView.canGoBack { webView.goBack() } }
    func goForward() { if webView.canGoForward { webView.goForward() } }

    func reload() {
        guard hasContent else { return }
        if webView.url == nil, let u = urlString {
            load(u)
        } else {
            webView.reload()
        }
    }

    func stopLoading() { webView.stopLoading() }

    /// Libère la page (fenêtre fermée) : chargement arrêté, médias fermés, délégués détachés.
    func tearDown() {
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        webView.stopLoading()
        webView.closeAllMediaPresentations(completionHandler: nil)
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.loadHTMLString("", baseURL: nil)
        onNotice = nil
    }

    // MARK: Gestes des mains

    /// Clic au point `content` (points du contenu) d'une zone web de taille `contentSize`. Le point est converti en
    /// fraction de la zone visible, puis en coordonnées CSS par la page (visualViewport) : juste quel que soit le zoom.
    func click(at content: NPoint, contentSize: NSize, completion: @escaping (BrowserEditableInfo?) -> Void) {
        guard hasContent, contentSize.width > 0, contentSize.height > 0 else {
            completion(nil)
            return
        }
        let fx = min(1, max(0, content.x / contentSize.width))
        let fy = min(1, max(0, content.y / contentSize.height))
        webView.callAsyncJavaScript(Self.clickScript, arguments: ["fx": fx, "fy": fy], in: nil, in: .defaultClient) { [weak self] result in
            MainActor.assumeIsolated {
                _ = self?.clickFinished(result, completion: completion)
            }
        }
    }

    private func clickFinished(_ result: Result<Any, Error>, completion: (BrowserEditableInfo?) -> Void) {
        guard case .success(let value) = result, let dict = value as? [String: Any] else {
            completion(nil)
            return
        }
        if (dict["blocked"] as? String) == "file" {
            notice("Envoi de fichiers désactivé")
            completion(nil)
            return
        }
        guard (dict["editable"] as? Bool) == true else {
            completion(nil)
            return
        }
        completion(BrowserEditableInfo(label: (dict["label"] as? String) ?? "",
                                       value: (dict["value"] as? String) ?? "",
                                       isSecure: (dict["secure"] as? Bool) ?? false,
                                       isMultiline: (dict["multiline"] as? Bool) ?? false))
    }

    /// Texte tapé dans le bandeau de saisie → champ de la page touché aux mains (`submit` : touche Entrée).
    func setEditableText(_ text: String, submit: Bool) {
        webView.callAsyncJavaScript(Self.setTextScript, arguments: ["text": text, "submit": submit],
                                    in: nil, in: .defaultClient, completionHandler: nil)
    }

    /// Le champ touché aux mains perd le focus (bandeau fermé).
    func blurEditable() {
        webView.callAsyncJavaScript(Self.blurScript, arguments: [:], in: nil, in: .defaultClient, completionHandler: nil)
    }

    /// Défilement natif de la page (`delta` : déplacement du doigt, points du contenu). Si la page elle-même ne
    /// bouge pas (bout de page, ou page dont le contenu défile dans un sous-cadre), le sous-cadre défilable sous le
    /// doigt est défilé par un script ponctuel. Renvoie vrai si la page native a bougé.
    @discardableResult
    func scroll(by delta: NPoint, at point: NPoint, contentSize: NSize, allowSubframe: Bool = true) -> Bool {
        let sv = webView.scrollView
        let inset = sv.adjustedContentInset
        let minX = -inset.left, minY = -inset.top
        let maxX = max(minX, sv.contentSize.width - sv.bounds.width + inset.right)
        let maxY = max(minY, sv.contentSize.height - sv.bounds.height + inset.bottom)
        let old = sv.contentOffset
        var o = old
        o.x = min(maxX, max(minX, o.x - CGFloat(delta.x)))
        o.y = min(maxY, max(minY, o.y - CGFloat(delta.y)))
        if abs(o.x - old.x) > 0.01 || abs(o.y - old.y) > 0.01 {
            sv.setContentOffset(o, animated: false)
            return true
        }
        if allowSubframe, hasContent, contentSize.width > 0, contentSize.height > 0 {
            let args: [String: Any] = [
                "fx": min(1, max(0, point.x / contentSize.width)),
                "fy": min(1, max(0, point.y / contentSize.height)),
                "dx": delta.x / contentSize.width,
                "dy": delta.y / contentSize.height,
            ]
            webView.callAsyncJavaScript(Self.subScrollScript, arguments: args, in: nil, in: .defaultClient,
                                        completionHandler: nil)
        }
        return false
    }

    // MARK: Scripts ponctuels (monde isolé)

    private static let pointScript = """
        const vv = window.visualViewport;
        const x = vv ? vv.offsetLeft + fx * vv.width : fx * window.innerWidth;
        const y = vv ? vv.offsetTop + fy * vv.height : fy * window.innerHeight;
        """

    static let clickScript = pointScript + """
        let el = document.elementFromPoint(x, y);
        if (!el) { return { hit: false }; }
        const base = { bubbles: true, cancelable: true, composed: true, view: window, clientX: x, clientY: y, button: 0, buttons: 1 };
        const fire = (type, Ctor, extra) => { try { el.dispatchEvent(new Ctor(type, Object.assign({}, base, extra || {}))); } catch (e) {} };
        if (window.PointerEvent) { fire('pointerdown', PointerEvent, { pointerId: 1, pointerType: 'mouse', isPrimary: true }); }
        fire('mousedown', MouseEvent);
        if (window.PointerEvent) { fire('pointerup', PointerEvent, { pointerId: 1, pointerType: 'mouse', isPrimary: true, buttons: 0 }); }
        fire('mouseup', MouseEvent, { buttons: 0 });
        const tag = (el.tagName || '').toLowerCase();
        const type = ((el.getAttribute && el.getAttribute('type')) || '').toLowerCase();
        if (tag === 'input' && type === 'file') { return { hit: true, blocked: 'file' }; }
        const textTypes = ['', 'text', 'search', 'email', 'url', 'tel', 'password', 'number'];
        const editable = el.isContentEditable || tag === 'textarea' || (tag === 'input' && textTypes.indexOf(type) >= 0);
        if (editable) {
            try { el.focus({ preventScroll: true }); } catch (e) { try { el.focus(); } catch (e2) {} }
            window.__nexusEditable = el;
            const label = el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.getAttribute('name') || el.getAttribute('title') || '';
            const secure = type === 'password';
            const value = secure ? '' : (el.isContentEditable ? (el.innerText || '') : (el.value || ''));
            return { hit: true, editable: true, label: String(label).slice(0, 80), value: String(value).slice(0, 4000),
                     secure: secure, multiline: tag === 'textarea' || el.isContentEditable };
        }
        const link = el.closest ? el.closest('a[href]') : null;
        if (link && link.target && link.target.toLowerCase() !== '_self' && link.target.toLowerCase() !== '_top' && link.target.toLowerCase() !== '_parent') {
            window.location.assign(link.href);
            return { hit: true, editable: false };
        }
        if (typeof el.click === 'function') { el.click(); } else { fire('click', MouseEvent, { buttons: 0 }); }
        return { hit: true, editable: false };
        """

    static let setTextScript = """
        const el = window.__nexusEditable;
        if (!el || !el.isConnected) { return false; }
        try { el.focus({ preventScroll: true }); } catch (e) {}
        if (el.isContentEditable) {
            el.textContent = text;
        } else {
            const proto = el.tagName.toLowerCase() === 'textarea' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
            const desc = Object.getOwnPropertyDescriptor(proto, 'value');
            if (desc && desc.set) { desc.set.call(el, text); } else { el.value = text; }
        }
        try { el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, data: text, inputType: 'insertText' })); }
        catch (e) { el.dispatchEvent(new Event('input', { bubbles: true })); }
        el.dispatchEvent(new Event('change', { bubbles: true }));
        if (submit) {
            const k = { key: 'Enter', code: 'Enter', bubbles: true, cancelable: true };
            const go = el.dispatchEvent(new KeyboardEvent('keydown', k));
            el.dispatchEvent(new KeyboardEvent('keypress', k));
            el.dispatchEvent(new KeyboardEvent('keyup', k));
            if (go && el.form && !el.isContentEditable && el.tagName.toLowerCase() !== 'textarea') {
                if (typeof el.form.requestSubmit === 'function') { el.form.requestSubmit(); } else { el.form.submit(); }
            }
        }
        return true;
        """

    static let blurScript = """
        const el = window.__nexusEditable;
        if (el && el.blur) { el.blur(); }
        window.__nexusEditable = null;
        return true;
        """

    static let subScrollScript = pointScript + """
        let el = document.elementFromPoint(x, y);
        const w = vv ? vv.width : window.innerWidth, h = vv ? vv.height : window.innerHeight;
        while (el && el !== document.body && el !== document.documentElement) {
            const s = window.getComputedStyle(el);
            const canY = (s.overflowY === 'auto' || s.overflowY === 'scroll') && el.scrollHeight > el.clientHeight;
            const canX = (s.overflowX === 'auto' || s.overflowX === 'scroll') && el.scrollWidth > el.clientWidth;
            if (canY || canX) { el.scrollBy(-dx * w, -dy * h); return true; }
            el = el.parentElement;
        }
        return false;
        """
}

// MARK: - Navigation : règles

extension BrowserPage: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else {
            decisionHandler(.cancel)
            return
        }
        if navigationAction.shouldPerformDownload {
            decisionHandler(.cancel)
            notice("Téléchargement bloqué")
            return
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let allowed: Set<String> = isMainFrame ? ["http", "https", "about"] : ["http", "https", "about", "data", "blob"]
        guard allowed.contains(scheme) else {
            decisionHandler(.cancel)
            if isMainFrame { notice("Lien vers une autre app bloqué") }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        var isAttachment = false
        if let http = navigationResponse.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition") {
            isAttachment = disposition.lowercased().hasPrefix("attachment")
        }
        if !navigationResponse.canShowMIMEType || isAttachment {
            decisionHandler(.cancel)
            if navigationResponse.isForMainFrame { notice("Téléchargement bloqué") }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        notice("Page rechargée (mémoire)")
        webView.reload()
    }

    private func report(_ error: Error) {
        let ns = error as NSError
        // Annulations (nouvelle navigation, téléchargement refusé : « chargement interrompu ») : silencieuses.
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && (ns.code == 102 || ns.code == 101) { return }
        refresh()
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorNotConnectedToInternet {
            notice("Pas de connexion Internet")
        } else {
            notice("Page inaccessible")
        }
    }
}

// MARK: - Fenêtres surgissantes, permissions

extension BrowserPage: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Lien « nouvel onglet » cliqué : ouvert dans la même fenêtre. Toute autre fenêtre surgissante : bloquée.
        if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(), BrowserAddress.allowedSchemes.contains(scheme) {
            webView.load(URLRequest(url: url))
        } else {
            notice("Fenêtre surgissante bloquée")
        }
        return nil
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
        notice(type == .microphone ? "Micro refusé aux sites" : "Caméra refusée aux sites")
    }

    func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }
}
