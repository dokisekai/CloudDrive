//
//  Components.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  统一 UI 基础组件库（状态徽章、标准弹窗容器、密码输入框、卡片容器）
//

import SwiftUI
import AppKit

// MARK: - 语义化状态徽章

struct StatusBadge: View {
    enum Kind {
        case mounted
        case locked
        case syncing
        case unmounted
        case error

        var color: Color {
            switch self {
            case .mounted:   return CDColor.Status.mounted
            case .locked:    return CDColor.Status.locked
            case .syncing:   return CDColor.Status.syncing
            case .unmounted: return CDColor.Status.unmounted
            case .error:     return CDColor.Status.error
            }
        }
    }

    let title: String
    let icon: String?
    let kind: Kind
    var showProgress: Bool = false

    init(_ title: String, icon: String? = nil, kind: Kind, showProgress: Bool = false) {
        self.title = title
        self.icon = icon
        self.kind = kind
        self.showProgress = showProgress
    }

    var body: some View {
        HStack(spacing: 4) {
            if showProgress {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
            } else if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
            } else {
                Circle()
                    .fill(kind.color)
                    .frame(width: 6, height: 6)
            }

            Text(title)
                .font(.system(size: 10, weight: .semibold))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(kind.color.opacity(0.12))
        .foregroundColor(kind.color)
        .clipShape(Capsule())
    }
}

// MARK: - 统一模态弹窗容器

struct SheetContainer<Content: View, FooterActions: View>: View {
    let title: String
    var subtitle: String? = nil
    var errorMessage: String? = nil
    let onClose: () -> Void
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footerActions: () -> FooterActions

    var body: some View {
        VStack(spacing: 0) {
            // 统一单层顶栏（禁止顶底重复取消按钮）
            HStack(alignment: .center, spacing: CDSpacing.md) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.title3.weight(.semibold))
                        .foregroundColor(.primary)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundColor(.secondary.opacity(0.75))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help(L("close"))
            }
            .padding(.horizontal, CDSpacing.xl - 4)
            .padding(.vertical, CDSpacing.md + 2)

            Divider()

            content()

            Divider()

            // Error explanations occupy their own full-width row; long raw
            // messages remain readable in a bounded scroll area, not truncated
            // beside destructive or recovery controls.
            VStack(alignment: .leading, spacing: CDSpacing.sm) {
                if let errorMessage, !errorMessage.isEmpty {
                    HStack(alignment: .top, spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(CDColor.Status.error)
                        ViewThatFits(in: .vertical) {
                            Text(errorMessage).fixedSize(horizontal: false, vertical: true)
                            ScrollView { Text(errorMessage).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true) }
                        }
                        .font(.caption)
                        .foregroundColor(CDColor.Status.error)
                        .frame(maxHeight: 140)
                        .help(errorMessage)
                    }
                }
                CDAdaptiveActions { footerActions() }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, CDSpacing.xl - 4)
            .padding(.vertical, CDSpacing.md)
        }
    }
}

/// Keep action titles at their native font size. Where a horizontal group
/// cannot fit translated labels, show the same actions in a trailing stack.
struct CDAdaptiveActions<ActionContent: View>: View {
    @ViewBuilder let actions: () -> ActionContent
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: CDSpacing.sm) { actions() }
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .trailing, spacing: CDSpacing.sm) { actions() }
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

// MARK: - 统一密码输入框（标配明文切换）

struct SecureInputField: View {
    let placeholder: String
    @Binding var text: String
    var icon: String? = nil
    var disabled: Bool = false
    var onSubmit: (() -> Void)? = nil

    @State private var isPlaintext = false

    var body: some View {
        HStack(spacing: CDSpacing.sm) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }

            Group {
                if isPlaintext {
                    TextField(placeholder, text: $text)
                } else {
                    SecureField(placeholder, text: $text)
                }
            }
            .textFieldStyle(.plain)
            .disabled(disabled)
            .onSubmit { onSubmit?() }

            Button {
                isPlaintext.toggle()
            } label: {
                Image(systemName: isPlaintext ? "eye.slash" : "eye")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlaintext ? L("pwd_toggle_hide") : L("pwd_toggle_show"))
            .help(isPlaintext ? L("pwd_toggle_hide") : L("pwd_toggle_show"))
            .disabled(disabled)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(CDColor.Surface.card)
        .cornerRadius(CDRadius.sm)
        .overlay(
            RoundedRectangle(cornerRadius: CDRadius.sm)
                .stroke(CDColor.Border.subtle, lineWidth: 1)
        )
    }
}

// MARK: - 统一卡片容器修饰器

struct CDCardStyle: ViewModifier {
    var cornerRadius: CGFloat = CDRadius.lg
    var borderColor: Color = CDColor.Border.subtle
    var borderWidth: CGFloat = 1
    var shadowOpacity: Double = 0.03
    var shadowRadius: CGFloat = 3
    var shadowY: CGFloat = 1

    func body(content: Content) -> some View {
        content
            .background(CDColor.Surface.card)
            .cornerRadius(cornerRadius)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(borderColor, lineWidth: borderWidth)
            )
            .shadow(color: Color.black.opacity(shadowOpacity), radius: shadowRadius, x: 0, y: shadowY)
    }
}

extension View {
    func cdCard(
        cornerRadius: CGFloat = CDRadius.lg,
        borderColor: Color = CDColor.Border.subtle,
        borderWidth: CGFloat = 1,
        shadowOpacity: Double = 0.03,
        shadowRadius: CGFloat = 3,
        shadowY: CGFloat = 1
    ) -> some View {
        modifier(
            CDCardStyle(
                cornerRadius: cornerRadius,
                borderColor: borderColor,
                borderWidth: borderWidth,
                shadowOpacity: shadowOpacity,
                shadowRadius: shadowRadius,
                shadowY: shadowY
            )
        )
    }
}

// MARK: - 页面与状态概览

/// Shared restrained visual hierarchy, compatible with system dark mode.
struct CDPageHeading: View {
    let title: String
    let subtitle: String
    let icon: String
    var tint: Color = .accentColor

    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 23)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CDCountTile: View {
    let title: String
    let value: Int
    let icon: String
    let tint: Color
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(selected ? Color.accentColor : tint)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.callout.weight(selected ? .semibold : .regular))
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .help(title)
                Spacer(minLength: 2)
                Text("\(value)")
                    .font(.callout.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.10) : CDColor.Surface.elevated.opacity(0.55), in: RoundedRectangle(cornerRadius: CDRadius.sm))
            .overlay(RoundedRectangle(cornerRadius: CDRadius.sm).strokeBorder(selected ? Color.accentColor.opacity(0.45) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct CDInfoBanner: View {
    let text: String
    var icon: String = "info.circle"
    var tint: Color = .secondary

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).font(.system(size: 14, weight: .medium)).foregroundStyle(tint)
            Text(text).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.07), in: RoundedRectangle(cornerRadius: CDRadius.md))
        .overlay(RoundedRectangle(cornerRadius: CDRadius.md).strokeBorder(tint.opacity(0.15), lineWidth: 1))
    }
}


// MARK: - Bounded list pagination
struct CDPageFooter: View {
    let page: Int
    let total: Int
    let pageSize: Int
    let visibleCount: Int
    let onPage: (Int) -> Void

    private var pageCount: Int { max(1, (total + pageSize - 1) / pageSize) }

    var body: some View {
        HStack(spacing: 10) {
            Text(L("ui.showing_1_2_total.f933ee98e0", "\(visibleCount)", "\(total)"))
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            Spacer(minLength: 8)
            Button { onPage(0) } label: { Image(systemName: "chevron.backward.to.line") }
                .disabled(page == 0).help(L("ui.first_page.110ba6afef"))
            Button { onPage(page - 1) } label: { Image(systemName: "chevron.backward") }
                .disabled(page == 0).help(L("ui.previous_page.1c59402f8f"))
            Text("\(page + 1) / \(pageCount)").font(.caption.weight(.medium)).monospacedDigit()
            Button { onPage(page + 1) } label: { Image(systemName: "chevron.forward") }
                .disabled(page + 1 >= pageCount).help(L("ui.next_page.ebc6acedff"))
            Button { onPage(pageCount - 1) } label: { Image(systemName: "chevron.forward.to.line") }
                .disabled(page + 1 >= pageCount).help(L("ui.last_page.c44662ba82"))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(CDColor.Surface.elevated)
    }
}
