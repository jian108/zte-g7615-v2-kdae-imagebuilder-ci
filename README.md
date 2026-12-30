# ZTE G7615 + G7615V2 ImageBuilder 打包（kdae + luci-app-daed）

不是直接源码全编出固件：先 `build-imagebuilder` 一次全编产 standalone
ImageBuilder（fxfall/ZWRT@next，zte/zx279133 双 profile，含 PON 包、
daed/kdae 与依赖、BTF 内核），之后 `package-image` 下载 IB 双 profile
组装，几分钟出固件。

- 源码：fxfall/ZWRT@next（target zte/zx279133，kernel 7.3.10，
  profile zte_g7615 / zte_g7615v2）。
- 核心：olicesx/dae@kdae（dae 重构分支，Go 1.27.4+eBPF CO-RE），
  经 QiuSimons/luci-app-daed@kix 的 daed 包集成（dae-wing API/UI +
  kdae core），面板 luci-app-daed，daed 默认禁用、监听 2023。
- PON：ZTE_ONU_COMMON_PACKAGES 已含 zte-pon-tools、luci-app-zte-pon+中文；
  G7615V2 另有 zte-fttrd/luci-app-zte-fttr（打包时只给 V2 加）。
- 两台不能混刷：G7615 (ZX279132 Syzygy 双 UBI，无 Syzygy U-Boot 不要
  直接 sysupgrade) / G7615V2 (ZX279133 动态 UBI)。
- flow offload 首启默认关（NPU 硬件卸载可能绕过 dae TC/eBPF 分流）；
  bpffs 开机挂载。honk 配置不能整份给 daed，IPv6/DNS 优化需在 daed 重做。
- daed 面板不要暴露 WAN。
