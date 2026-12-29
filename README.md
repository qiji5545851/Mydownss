# 我的下载器（未签名 IPA 源码）

SwiftUI 下载器：粘贴 http/https 直链、多任务队列、后台下载、暂停/断点续传、完成后保存/分享，文件在「文件」App 可见。磁力链接暂不支持。

## 为什么没有现成的 .ipa 文件
编译 iOS App 需要 macOS + Xcode，我的运行环境是 Linux，没有 Swift 工具链，无法直接产出可运行的 IPA。硬打包一个空壳 IPA 签名后也打不开，所以不做假的。

## 怎么得到未签名 IPA（免费，约5分钟）
1. 在 GitHub 新建一个仓库，把本文件夹全部文件上传（包括 .github/workflows/build-ipa.yml）。
2. 打开仓库的 Actions 页，运行 "Build unsigned IPA"（push 后也会自动跑）。
3. 跑完后在该次运行页面底部 Artifacts 下载 MyDownloader-unsigned-ipa，解压得到 .ipa。
4. 用 AltStore 或 Sideloadly 配自己的 Apple ID 签名安装（免费账号 7 天过期，需重签；AltStore 可自动续签）。

## 有 Mac 的话
用 Xcode 新建 iOS App 项目，把 MyDownloader/ 下三个文件替换进去，选自己的签名团队直接装到手机，不用 IPA。
