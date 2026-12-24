# Architecture / 架构索引

当前规范按功能分组，历史设计与实现变化见 ../archive/。

- [整体架构与层级](overview.md)
- [加密库操作层](encrypted-vault-operation-layer.md) · [文件抽象层评审](file-layer-abstraction-review.md)
- [同步规格](sync-specification.md) · [远端一致性](remote-consistency-scan.md) · [数据安全边界](data-safety-review.md)
- [驱动合同](storage-driver-contract.md) · [存储协议矩阵](storage-matrix.md)
- [目录展示缓存](directory-presentation-cache-design.md) · [包文件与符号链接](finder-package-link-design.md)
- [回收站内部目录](vault-system-area-trash-design.md) · [格式专项](formats/README.md)

协议能否提供条件操作、强版本、目录枚举等请以各驱动能力和实测资格为准。
