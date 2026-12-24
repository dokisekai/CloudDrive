# Public source build / 公开源码构建

This source snapshot excludes private development history, operator settings,
account credentials, workstation investigation logs, and unused private design iterations. All actual app-target assets and build inputs remain in the tree. The combined
application uses AGPLv3; previous MIT notices remain in LICENSE-MIT.txt.
The official build uses the same documented Cryptomator format and code but
its signing material and deployment-specific OAuth registration values are not distributed.

## Build locally
macOS 15.1+ and compatible Xcode. Open CloudDrive.xcodeproj and use the
CloudDrive scheme or `xcodebuild -scheme CloudDrive -configuration Debug CODE_SIGNING_ALLOWED=NO build`
for compile-only verification. Resolve dependencies from Package.resolved;
use the pinned native bridge build scripts for native SMB/NFS.
A locally signed build requires your own valid compatible signing configuration;
do not install it over an official app or attempt to transfer the official
File Provider domains to another identity.

## OAuth
The tracked public catalog intentionally contains no registered client IDs.
Without a local registration, OAuth providers remain unavailable; standard
storage protocols can still be used. Copy Config/CloudOAuth.local.example.plist
to Config/CloudOAuth.local.plist, restrict permissions to 0600 and fill only
your own registrations. The local plist format can contain
`registrations.qualification` and `registrations.production` dictionaries,
each mapping a provider (googleDrive, dropbox, oneDrive) to
`{"clientID": "..."}`. Google desktop registration credentials go under
the client ID itself, as `{"desktopClientCredential": "..."}`.
Create ignored Config/CloudOAuth.local.xcconfig containing
`CLOUDDRIVE_OAUTH_LOCAL_CONFIG = $(SRCROOT)/Config/CloudOAuth.local.plist`.
The app uses the selected build profile. Do not include user OAuth access or
refresh tokens in any file. Do not commit the local plist or xcconfig.

## 中文说明
这是用于公开审查的对应源码，剥离开发机配置、私有历史、个人凭据和内部调查日志。
组合应用按 AGPLv3 提供，原 MIT 版权声明保留。公开源码可以编译；
官方 Apple 签名、开发者 OAuth 本地注册配置不包含在源码中。
OAuth 使用者自行配置开发者注册（见上文），普通网盘协议不依赖此配置。
本地自行签名的 App 不应直接覆盖官方签名版或接管原访达域。
