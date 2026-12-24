import SwiftUI
import CloudDriveCore
import CloudDriveContracts
import CloudDriveStorage

/// A compact provider row for the connection editor. Selection belongs to the
/// sheet; the row never changes storage capabilities or persists credentials.
struct DriveProviderRow: View {
    let title: String
    let subtitle: String
    let symbol: String
    let tint: Color
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 34, height: 34)
                    .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle).font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 3)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .font(.system(size: 14, weight: .medium))
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Color.accentColor.opacity(0.10) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct ProtocolSelectionCard: View {
    let type: StorageType
    let isSelected: Bool
    let action: () -> Void

    static func title(_ type: StorageType) -> String {
        switch type {
        case .s3: return "Amazon S3"
        case .smb: return "SMB"
        case .ftp: return "FTP / FTPS"
        case .nfs: return "NFS"
        default: return type.localizedName
        }
    }
    static func subtitle(_ type: StorageType) -> String {
        switch type {
        case .webdav: return L("ui.nas_nextcloud_alist.7ab161b850")
        case .s3: return L("ui.object_storage_minio.63bcb4daf4")
        case .smb: return L("ui.windows_nas_shares.d4436e3909")
        case .ftp: return L("ui.file_servers.a8abea43dc")
        case .nfs: return L("ui.private_network_shares.291ac84d2e")
        default: return type.localizedName
        }
    }
    var body: some View {
        DriveProviderRow(title: Self.title(type), subtitle: Self.subtitle(type),
                         symbol: type.iconName, tint: type.themeColor, isSelected: isSelected, action: action)
    }
}

extension CloudOAuthProvider {
    var connectionIcon: String {
        switch self {
        case .googleDrive: return "triangle.fill"
        case .dropbox: return "shippingbox.fill"
        case .oneDrive: return "cloud.fill"
        }
    }
    var connectionTint: Color {
        switch self {
        case .googleDrive: return .green
        case .dropbox, .oneDrive: return .blue
        }
    }
}
