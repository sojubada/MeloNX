//
//  TVGlass.swift
//  MeloNX tvOS
//
//  Glass look for the menus: frosted panels over a blurred, dimmed backdrop
//  taken from the game in focus. tvOS 16 has no Liquid Glass API, so this is
//  built from materials: ultraThinMaterial, a light gradient rim, soft shadow.
//  Sized for a 55" TV at about 3 m.
//

import SwiftUI
import UIKit

enum TVGlassStyle {
    static let corner: CGFloat = 30
    static let rim = LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.08), .white.opacity(0.22)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing)
    static let accent = Color(red: 0.36, green: 0.78, blue: 1.0)
}

extension View {
    /// A frosted panel.
    func glassPanel(_ corner: CGFloat = TVGlassStyle.corner, padding: CGFloat = 32) -> some View {
        self
            .padding(padding)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(TVGlassStyle.rim, lineWidth: 1.5))
            .shadow(color: .black.opacity(0.35), radius: 30, y: 16)
    }
}

/// Behind every menu screen: the focused game's artwork, blurred and darkened.
struct TVAmbientBackdrop: View {
    let image: UIImage?

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.05, green: 0.07, blue: 0.16), Color(red: 0.14, green: 0.05, blue: 0.20)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if let image {
                // As an overlay, clipped: a filling image reports its own size (a square
                // icon = 1920×1920 on a 1080p screen), which made every ZStack holding
                // this backdrop taller than the screen and pushed its page 420 pt up.
                Color.clear
                    .overlay(Image(uiImage: image).resizable().aspectRatio(contentMode: .fill))
                    .clipped()
                    .blur(radius: 90)
                    .saturation(1.4)
                    .opacity(0.75)
                    .transition(.opacity)
                    .id(image)
            }
            LinearGradient(colors: [.black.opacity(0.15), .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.6), value: image)
    }
}

/// Row inside a glass panel: lights up when focused (tvOS gives plain buttons no
/// focus look of their own).
struct TVGlassRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TVGlassRow(configuration: configuration)
    }
}

private struct TVGlassRow: View {
    let configuration: ButtonStyle.Configuration
    @Environment(\.isFocused) private var focused

    var body: some View {
        configuration.label
            .font(.title3)
            .foregroundColor(focused ? .black : .white)
            .padding(.horizontal, 28)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(focused ? Color.white.opacity(0.92) : Color.white.opacity(configuration.isPressed ? 0.2 : 0.07))
            )
            .scaleEffect(focused ? 1.02 : 1)
            .shadow(color: .black.opacity(focused ? 0.35 : 0), radius: 18, y: 8)
            .animation(.easeOut(duration: 0.15), value: focused)
    }
}

/// The large call to action (Play).
struct TVGlassProminentStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TVGlassProminent(configuration: configuration)
    }
}

private struct TVGlassProminent: View {
    let configuration: ButtonStyle.Configuration
    @Environment(\.isFocused) private var focused

    var body: some View {
        configuration.label
            .font(.title2.bold())
            .foregroundColor(focused ? .black : .white)
            .padding(.horizontal, 56)
            .padding(.vertical, 24)
            .background(
                Capsule().fill(focused ? AnyShapeStyle(Color.white) : AnyShapeStyle(TVGlassStyle.accent.opacity(0.45)))
            )
            .overlay(Capsule().strokeBorder(TVGlassStyle.rim, lineWidth: 1.5))
            .scaleEffect(focused ? 1.08 : 1)
            .shadow(color: TVGlassStyle.accent.opacity(focused ? 0.6 : 0.2), radius: focused ? 30 : 12)
            .animation(.easeOut(duration: 0.15), value: focused)
    }
}

/// Small status capsule (JIT, keys, firmware…).
struct TVGlassPill: View {
    let label: String
    let value: String
    let ok: Bool
    var optional = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: ok ? "checkmark.circle.fill" : (optional ? "minus.circle.fill" : "exclamationmark.triangle.fill"))
                .foregroundColor(ok ? .green : (optional ? .yellow : .orange))
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption2).foregroundColor(.white.opacity(0.65))
                Text(value).font(.callout.weight(.semibold)).lineLimit(1)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(TVGlassStyle.rim, lineWidth: 1))
    }
}

/// A section of a glass page: title over a frosted panel.
struct TVGlassSection<Content: View>: View {
    let title: String
    var footer: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title3.weight(.semibold)).foregroundColor(.white.opacity(0.85)).padding(.leading, 8)
            VStack(alignment: .leading, spacing: 10) { content() }
                .glassPanel(26, padding: 18)
            if let footer {
                Text(footer).font(.callout).foregroundColor(.white.opacity(0.6)).padding(.leading, 8)
            }
        }
    }
}

/// Decoded icons by game file. GameInfo.icon decodes the image on every access,
/// which SwiftUI did on every render of every tile.
enum TVIconCache {
    private static var cache: [URL: UIImage] = [:]

    static func icon(for game: GameInfo) -> UIImage? {
        if let hit = cache[game.fileURL] { return hit }
        guard let data = game.iconData, let image = UIImage(data: data) else { return nil }
        cache[game.fileURL] = image
        return image
    }
}
