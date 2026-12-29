import Cocoa
import SwiftUI

/// Local Mac ring colors. Built-in rows use the Connect target, even when a connection is replaced.
/// Manually added apps use the connection ID, so two apps with the same name can have different colors.
final class AppRingColors: ObservableObject {
    static let shared = AppRingColors()
    private static let preference = "connectedAppRingColors"
    private static let file = Deployment.support.appendingPathComponent("connected-app-colors.json")
    // The same sRGB defaults are sent to the board, independent of the Mac's appearance.
    private static let defaults = ["claude": 0xFF9F0A, "gpt": 0x30D158, "other": 0x5AC8FA]

    private struct Preferences: Codable, Equatable {
        let custom: [String: Int]
        let defaults: [String: Int]
    }

    @Published private var saved: [String: Int]

    private init() {
        saved = [:]
        guard !API.preview else { return }
        let previous = (try? Data(contentsOf: Self.file)).flatMap {
            try? JSONDecoder().decode(Preferences.self, from: $0)
        }
        saved = previous?.custom ?? UserDefaults.standard.dictionary(forKey: Self.preference) as? [String: Int] ?? [:]
        let prefs = Preferences(custom: saved, defaults: Self.defaults)
        if prefs != previous && (previous != nil || !FileManager.default.fileExists(atPath: Self.file.path)) {
            do { try Self.write(prefs) }
            catch { NSLog("Could not save app ring colors: %@", error.localizedDescription) }
        }
    }

    private static func write(_ prefs: Preferences) throws {
        try FileManager.default.createDirectory(at: Deployment.support, withIntermediateDirectories: true)
        try JSONEncoder().encode(prefs).write(to: file, options: .atomic)
    }

    static func defaultOwner(for key: String) -> String {
        switch key {
        case "claude", "claude_code": return "claude"
        case "codex": return "gpt"
        default: return "other"
        }
    }

    static func rgbValue(_ color: NSColor) -> Int? {
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        func byte(_ channel: CGFloat) -> Int { Int((min(1, max(0, channel)) * 255).rounded()) }
        return (byte(srgb.redComponent) << 16) | (byte(srgb.greenComponent) << 8) | byte(srgb.blueComponent)
    }

    func customColor(for key: String) -> NSColor? {
        guard let value = saved[key], (0...0xFFFFFF).contains(value) else { return nil }
        return Self.color(from: value)
    }

    static func color(from value: Int) -> NSColor {
        return NSColor(srgbRed: CGFloat(value >> 16) / 255,
                       green: CGFloat((value >> 8) & 255) / 255,
                       blue: CGFloat(value & 255) / 255, alpha: 1)
    }

    func color(for key: String) -> NSColor {
        customColor(for: key) ?? Self.defaultColor(for: key)
    }

    func applying(to view: FaceView, for key: String?) -> FaceView {
        guard let key else { return view }
        var styled = view
        styled.ringColor = color(for: key)
        return styled
    }

    static func defaultColor(for key: String) -> NSColor {
        color(from: defaults[defaultOwner(for: key)] ?? 0xFFFFFF)
    }

    func set(_ color: NSColor?, for key: String) {
        let value: Int?
        if let color {
            guard let rgb = Self.rgbValue(color) else { return }
            value = rgb
        } else {
            value = nil
        }
        guard saved[key] != value else { return }
        var next = saved
        next[key] = value
        if !API.preview {
            do { try Self.write(Preferences(custom: next, defaults: Self.defaults)) }
            catch {
                NSApp.presentError(error)
                return
            }
        }
        saved = next
    }
}

struct AppColorButton: View {
    let title: String
    let colorKey: String
    @ObservedObject private var colors = AppRingColors.shared

    var body: some View {
        let label = String(format: L("Change %@ color…"), title)
        Button { AppColorWindow.show(title: title, colorKey: colorKey) } label: {
            Circle().fill(Color(nsColor: colors.color(for: colorKey)))
                .overlay(Circle().strokeBorder(.primary.opacity(0.16), lineWidth: 1))
                .frame(width: 14, height: 14)
                .frame(width: 22, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}

final class AppColorWindow: NSPanel {
    private static var window: AppColorWindow?
    private static let size = NSSize(width: 320, height: 238)
    private var colorKey = ""
    private var colorPanel: NSColorPanel?

    private init() {
        super.init(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.titled, .closable],
                   backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
    }

    static func show(title: String, colorKey: String) {
        let picker = window ?? AppColorWindow()
        window = picker
        picker.present(title: title, colorKey: colorKey)
    }

    static func dismiss(colorKey: String? = nil) {
        guard let window, colorKey == nil || window.colorKey == colorKey else { return }
        window.close()
    }

    private func present(title appName: String, colorKey: String) {
        closeColorPanel()
        self.colorKey = colorKey
        title = String(format: L("%@ Color"), appName)
        let editor = AppColorEditor(title: appName, colorKey: colorKey,
                                    select: { [weak self] color in self?.select(color) },
                                    openOther: { [weak self] in self?.openOther() },
                                    done: { [weak self] in self?.close() })
        contentView = NSHostingView(rootView: editor.frame(width: Self.size.width, height: Self.size.height))
        setContentSize(Self.size)
        if !isVisible {
            if let parent = NSApp.keyWindow, let screen = parent.screen?.visibleFrame {
                let right = parent.frame.maxX + 12
                let x = right + frame.width <= screen.maxX ? right : max(screen.minX, parent.frame.minX - frame.width - 12)
                setFrameTopLeftPoint(NSPoint(x: x, y: min(parent.frame.maxY, screen.maxY)))
            } else {
                center()
            }
        }
        makeKeyAndOrderFront(nil)
    }

    private func select(_ color: NSColor?) {
        closeColorPanel()
        AppRingColors.shared.set(color, for: colorKey)
    }

    private func openOther() {
        let panel = NSColorPanel.shared
        panel.setTarget(nil)
        panel.setAction(nil)
        panel.showsAlpha = false
        panel.isContinuous = true
        panel.color = AppRingColors.shared.color(for: colorKey)
        panel.setTarget(self)
        panel.setAction(#selector(colorChanged(_:)))
        colorPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func colorChanged(_ panel: NSColorPanel) {
        AppRingColors.shared.set(panel.color, for: colorKey)
    }

    private func closeColorPanel() {
        guard let panel = colorPanel else { return }
        panel.setTarget(nil)
        panel.setAction(nil)
        panel.orderOut(nil)
        colorPanel = nil
    }

    override func cancelOperation(_ sender: Any?) { close() }

    override func close() {
        closeColorPanel()
        super.close()
    }
}

private struct AppColorEditor: View {
    let title: String
    let colorKey: String
    let select: (NSColor?) -> Void
    let openOther: () -> Void
    let done: () -> Void
    @ObservedObject private var colors = AppRingColors.shared

    private static let fire = Campfire()
    private static let pose: Pose = {
        var pose = Pose()
        pose.v[P.left] = 100
        pose.v[P.right] = 100
        pose.v[P.width] = 48
        pose.v[P.smile] = 32
        return pose
    }()
    // A chosen swatch keeps its RGB value across appearances. The default follows the renderer.
    private static let presets: [(name: String, rgb: Int, owner: String?)] = [
        ("Red", 0xFF453A, nil), ("Orange", 0xFF9F0A, "claude"),
        ("Yellow", 0xFFD60A, nil), ("Green", 0x30D158, "gpt"),
        ("Sky Blue", 0x5AC8FA, "other"), ("Blue", 0x0A84FF, nil),
        ("Purple", 0xBF5AF2, nil), ("Pink", 0xFF375F, nil),
        ("Magenta", 0xE879F9, nil), ("White", 0xFFFFFF, nil)
    ]

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Image(nsImage: sample).accessibilityHidden(true)
                Text(title).font(.headline).lineLimit(1).truncationMode(.tail)
            }
            .frame(maxWidth: .infinity)
            Divider()
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 5), spacing: 4) {
                ForEach(Self.presets, id: \.name) { preset in
                    let owner = AppRingColors.defaultOwner(for: colorKey)
                    let isDefault = preset.owner == owner
                    let color = isDefault ? AppRingColors.defaultColor(for: colorKey) : AppRingColors.color(from: preset.rgb)
                    swatch(preset.name, color, isDefault: isDefault)
                }
            }
            Divider()
            HStack {
                Button(L("Other Color…"), action: openOther)
                Button(L("Use Default")) { select(nil) }
                    .disabled(colors.customColor(for: colorKey) == nil)
                Spacer(minLength: 0)
                Button(L("Done"), action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    private var sample: NSImage {
        var view = FaceView()
        view.ringColor = colors.color(for: colorKey)
        if Youngil2D.menuIcon {
            return YoungilMenuIcon.image(side: 58, view: view, pose: YoungilMenuIcon.restingPose(now: 0), now: 0)
        }
        return renderFace(side: 58, inset: 0, view: view, pose: Self.pose, fire: Self.fire, now: 0)
    }

    private func swatch(_ name: String, _ color: NSColor, isDefault: Bool) -> some View {
        let custom = colors.customColor(for: colorKey)
        let selected = isDefault ? custom == nil : custom.map { AppRingColors.rgbValue($0) == AppRingColors.rgbValue(color) } ?? false
        let label = L(name) + (isDefault ? " · " + L("Default") : "")
        return Button { select(isDefault ? nil : color) } label: {
            VStack(spacing: 2) {
                Circle().fill(Color(nsColor: color))
                    .overlay(Circle().strokeBorder(.primary.opacity(0.2), lineWidth: 1))
                    .overlay {
                        if selected {
                            Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white).shadow(color: .black, radius: 1)
                        }
                    }
                    .frame(width: 28, height: 28)
                Text(isDefault ? L("Default") : " ").font(.system(size: 9)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(label)
    }
}
