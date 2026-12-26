# 本机离线验收包

在 Apple Silicon、macOS 14+、已安装本地 Xcode / Swift 6 的 Mac 上，从 **跟踪文件干净** 的工作树执行：

```bash
scripts/build_acceptance_app.sh --output-dir "/private/tmp/SpaceGuard-acceptance-$(uuidgen)"
```

输出目录必须为新名字，父目录须已存在于系统临时目录或 `/private/tmp` 内。每次对当前 Git 提交做本地快照并使用独立编译缓存；仅接受无外部依赖的清单。成功后输出 `SpaceGuard.app`、ZIP、`build-info.txt`、`SHA256SUMS` 和校验日志。禁止覆盖；失败后保留新目录中有用的诊断，请另换一个新目录重试。

脚本显式使用 SwiftPM 的 **native** 后端：构建和查询产物路径使用同一组参数，不依赖 Swift 6.4 的默认后端。工具链若不再支持 native 或不再产出兼容的编译描述，脚本会停止，不生成可分发 ZIP。脚本使用 SwiftPM 的 release 编译描述，只在临时构建目录为本次封包调整生成的资源访问器；源码和仓库配置保持不变。临时目录在退出时清除。解包后的成品重新验签和检查架构；离线探针用同一访问器与生产本地化加载器执行，只启动独立探针，不打开应用窗口。

该包仅作内部验收，不安装、上传、发布或注册 URL。不使用开发者证书、钥匙串或公证，也不改变系统设置；不应把临时 ad-hoc 签名当作对外分发签名。最终版的实际窗口启动和手工验收另行进行。
