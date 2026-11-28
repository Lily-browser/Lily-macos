import AppKit
import Testing
import WebKit
@testable import LilyCore

@Suite @MainActor struct LinkMenuTests {
    func item(_ id: String, _ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.identifier = NSUserInterfaceItemIdentifier(id)
        return item
    }

    @Test func webKitItemsGetIconsAndTabWording() {
        let menu = NSMenu()
        menu.addItem(item("WKMenuItemIdentifierOpenLinkInNewWindow", "Open Link in New Window"))
        menu.addItem(item("WKMenuItemIdentifierCopyLink", "Copy Link"))
        menu.addItem(item("WKMenuItemIdentifierInspectElement", "Inspect Element"))
        menu.addItem(item("SomethingWebKitAddsLater", "Unknown"))
        BrowserWebView.restyle(menu)
        #expect(menu.items[0].title == "Open Link in New Tab")
        #expect(menu.items.prefix(3).allSatisfy { $0.image != nil })
        #expect(menu.items[2].title == "Inspect Element") // WebKit's own wording kept
        #expect(menu.items[3].image == nil && menu.items[3].title == "Unknown") // unknown items untouched
    }

    /// WebKit reads the item's representedObject back when it forwards the action; replacing it
    /// crashed the second Inspect Element (#223).
    @Test func routingInspectElementKeepsWebKitsRepresentedObject() {
        final class Target: NSObject { @objc func inspect(_ sender: Any?) {} }
        let target = Target()
        let webKitsObject = NSObject()
        let inspect = item("WKMenuItemIdentifierInspectElement", "Inspect Element")
        inspect.target = target
        inspect.action = #selector(Target.inspect(_:))
        inspect.representedObject = webKitsObject
        let menu = NSMenu()
        menu.addItem(inspect)
        let view = BrowserWebView(frame: .zero, configuration: WKWebViewConfiguration())
        BrowserWebView.routeInspectElement(in: menu, through: view)
        #expect(inspect.target === view)
        #expect(inspect.representedObject as AnyObject === webKitsObject)
        let original = view.originalInspectAction(of: inspect)
        #expect(original?.target === target && original?.action == #selector(Target.inspect(_:)))
        BrowserWebView.routeInspectElement(in: menu, through: view) // a second pass leaves it alone
        #expect(view.originalInspectAction(of: inspect)?.target === target)
    }

    @Test func openLinkInNewTabComesFirst() {
        let menu = NSMenu()
        menu.addItem(item("WKMenuItemIdentifierOpenLink", "Open Link"))
        menu.addItem(item("WKMenuItemIdentifierOpenLinkInNewWindow", "Open Link in New Window"))
        menu.addItem(item("WKMenuItemIdentifierCopyLink", "Copy Link"))
        BrowserWebView.dropOpenLink(from: menu)
        BrowserWebView.restyle(menu)
        #expect(menu.items.map(\.title) == ["Open Link in New Tab", "Copy Link"])
        let image = NSMenu()
        image.addItem(item("WKMenuItemIdentifierCopyImage", "Copy Image"))
        BrowserWebView.dropOpenLink(from: image)
        #expect(image.items.count == 1) // menus without a link are untouched
    }

    @Test func everySymbolExists() {
        for (id, style) in BrowserWebView.restyle {
            #expect(NSImage(systemSymbolName: style.symbol, accessibilityDescription: nil) != nil, "\(id): \(style.symbol)")
        }
        #expect(NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil) != nil)
    }
}
