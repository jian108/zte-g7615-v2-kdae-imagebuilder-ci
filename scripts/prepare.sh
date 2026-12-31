#!/usr/bin/env bash
# Prepare fxfall/ZWRT@next tree for ZTE G7615+G7615V2 ImageBuilder
# production with kdae (olicesx/dae@kdae) + QiuSimons luci-app-daed.
# Env: OPENWRT_DIR DAE_SRC DAED_PKGS_DIR DAE_REPO DAE_SHA CONFIG_SEED
#      OVERLAY_DIR META_DIR DISABLE_FLOW_OFFLOAD
set -euo pipefail
: "${OPENWRT_DIR:?}" "${DAE_SRC:?}" "${DAED_PKGS_DIR:?}" "${DAE_REPO:?}" "${DAE_SHA:?}" "${CONFIG_SEED:?}" "${OVERLAY_DIR:?}"
META_DIR="${META_DIR:-$OPENWRT_DIR/../artifacts-meta}"; mkdir -p "$META_DIR"
export GIT_TERMINAL_PROMPT=0
cd "$OPENWRT_DIR"
for dev in zte_g7615 zte_g7615v2; do
  grep -Rqs "define Device/${dev}$" target/linux/zte/image/ || {
    echo "::error::Device/${dev} not found (wrong repo/branch?)"
    grep -rhoE 'define Device/[A-Za-z0-9_-]*g7615[A-Za-z0-9_-]*' target/linux/zte/image/ | sort -u || true
    exit 1; }
done
grep -q '^KERNEL_PATCHVER:=7.3$' target/linux/zte/Makefile || {
  echo "::error::KERNEL_PATCHVER != 7.3 (fxfall/ZWRT@next changed?)"
  grep KERNEL_PATCHVER target/linux/zte/Makefile || true; exit 1; }
# kdae 源码与 QiuSimons 包定义必须齐全（daed 包在同一仓库 daed/ 下，
# dae-core clone 目标换成 kdae 精确 SHA，见注入段 patch+断言）
test -f "$DAE_SRC/go.mod"
test -f "$DAE_SRC/control/control.go"
test -f "$DAED_PKGS_DIR/daed/Makefile"
test -f "$DAED_PKGS_DIR/luci-app-daed/Makefile"
grep -E '^go ' "$DAE_SRC/go.mod"
grep -E '^LUCI_DEPENDS' "$DAED_PKGS_DIR/luci-app-daed/Makefile"
# PON 包定义必须存在（DEVICE_PACKAGES 引用，缺了 defconfig 会静默丢；
# luci-app-zte-pon/fttr 可能来自 fxfall luci feed，feeds install 后再查）
for p in zte-pon-tools zte-fttrd; do
  grep -Rqs "define Package/${p}$" package/ target/ 2>/dev/null || \
    echo "::warning::package def $p not found in tree (may come from feed)"
done
# IB standalone 会为 subtarget 全部 profile 生成 kernel FIT；star_sg659hz
# kernel slot 仅 0x600000（可用 5.5MiB），带 BTF 的 kernel 装不下，
# target/linux install 硬失败（ZTE IB run #1 实测）。只打包双机，
# 从 IB 树去掉这个 community profile（auto-include，删文件不影响 Config.in）。
rm -f target/linux/zte/image/boards/community/star_sg659hz.mk
test ! -e target/linux/zte/image/boards/community/star_sg659hz.mk
./scripts/feeds update -a
./scripts/feeds install -a
# Go 版本：kdae go.mod 要求 go 1.27.4；fxfall feeds 钉的 immortalwrt
# packages 里 GO_DEFAULT_VERSION=1.26（golang1.27=1.27.4 在 feed 里），
# 不切默认 daed 编译才报 go.mod requires go >= 1.27.4（PassWall2 教训：
# 查 feed 默认值不是最新版）。切到 1.27 并断言，无包钉旧 host Go。
GO_VALUES=feeds/packages/lang/golang/golang-values.mk
test -f "$GO_VALUES"
grep -E '^GO_DEFAULT_VERSION' "$GO_VALUES"
sed -i -E 's@^GO_DEFAULT_VERSION:=.*@GO_DEFAULT_VERSION:=1.27@' "$GO_VALUES"
grep -qx 'GO_DEFAULT_VERSION:=1.27' "$GO_VALUES" || {
  echo "::error::GO_DEFAULT_VERSION switch to 1.27 failed"; exit 1; }
grep -qE '^GO_VERSION_PATCH:=([4-9]|[0-9]{2,})$' \
  feeds/packages/lang/golang/golang1.27/Makefile || {
  echo "::error::feed golang1.27 patch < 4, kdae needs go 1.27.4"
  grep -E '^GO_VERSION' feeds/packages/lang/golang/golang1.27/Makefile || true
  exit 1; }
# feed 同名包遮蔽：packages/luci feed 可能有 daed/luci-app-daed/dae/honk，
# 删符号链接确保选注入版（PT1570 kdae 同做法）
for name in daed luci-app-daed dae honk luci-app-honk vmlinux-btf vmlinux-btf-builtin; do
  find package/feeds -maxdepth 2 -name "$name" -type l -delete 2>/dev/null || true
done
# --- Inject daed packages (QiuSimons defs, core -> kdae) ---
mkdir -p package/dae
for name in daed luci-app-daed; do
  rm -rf "package/dae/$name"
  cp -a "$DAED_PKGS_DIR/$name" "package/dae/$name"
done
# 真机修复（2026-12-31 G7615V2 实测）：luci_daed 的 start_service 用
# sed '/run/i\ procd_set_param env DAE_LOCATION_ASSET=...' 运行时改
# /etc/init.d/daed，首个 /run/ 匹配是 cleanup_netns 里的
# /run/netns/daens，env 行被插进 cleanup_netns 函数体、在
# procd_open_instance 之外执行，procd 因此建出无 command 的
# daed::env 实例（logread 反复 "Not starting instance daed::env"），
# 且 DAE_LOCATION_ASSET 从未真正传给 daed 实例。修法：构建期直接把
# env 行写进 daed.init 的 instance 内、删掉 luci_daed 的运行时 sed；
# 同时 stop 时清理残留 tc hook（kdae reload 报 tcx link file exists
# 后回滚也失败，残留 hook 会毒化下一次启动），并显式 reload_service
# 走全量 restart。DAE_DISABLE_NETKIT=1 让 kdae 回退 veth 数据面避开
# netkit dae0peer 上的 tcx 重载冲突（上游 issue 提及该 env 开关；
# 若当前 kdae 不识别也只是无害环境变量，真机验证）。
python3 - <<'PYEOF'
import pathlib
init = pathlib.Path("package/dae/daed/files/daed.init")
t = init.read_text()
anchor = '\tprocd_open_instance "$CONF"\n'
assert t.count(anchor) == 1, "daed.init procd_open_instance anchor not found"
if "DAE_LOCATION_ASSET" not in t:
    t = t.replace(anchor, anchor +
                  '\tprocd_set_param env DAE_LOCATION_ASSET="/usr/share/v2ray" DAE_DISABLE_NETKIT="1"\n')
# 上游 kix 的 stop_service 无空行（run #3 实测断言失败于此：
# 假设的带空行形状不存在）。按真实形状精确匹配，仍带断言防上游改版。
old_stop = 'stop_service() {\n\tprocd_kill "$CONF" ""\n\tcleanup_netns\n}'
new_stop = ('stop_service() {\n\tprocd_kill "$CONF" ""\n\tcleanup_netns\n'
            '\tfor dev in dae0peer dae0 br-lan; do\n'
            '\t\ttc filter del dev "$dev" ingress 2>/dev/null\n'
            '\tdone\n}\n\n'
            'reload_service() {\n\trestart\n}')
assert t.count(old_stop) == 1, "daed.init stop_service shape changed"
t = t.replace(old_stop, new_stop)
init.write_text(t)
print("patched daed.init: env in instance, tc cleanup on stop, reload=restart")
luci_init = pathlib.Path("package/dae/luci-app-daed/root/etc/init.d/luci_daed")
t = luci_init.read_text()
lines = t.splitlines(keepends=True)
kept = [ln for ln in lines if "DAE_LOCATION_ASSET" not in ln
        and ln.strip() != '"/etc/init.d/daed"']
assert len(kept) < len(lines), "luci_daed sed hack line not found"
luci_init.write_text("".join(kept))
print("patched luci_daed: removed runtime sed hack")
basic = pathlib.Path("package/dae/luci-app-daed/luasrc/model/cbi/daed/basic.lua")
t = basic.read_text()
old_apply = 'luci.sys.exec("/etc/init.d/daed restart")'
assert t.count(old_apply) == 1, "basic.lua on_after_apply shape changed"
t = t.replace(old_apply,
              'luci.sys.exec("/etc/init.d/luci_daed restart; /etc/init.d/daed restart")')
basic.write_text(t)
print("patched basic.lua: apply restarts luci_daed + daed")
PYEOF
grep -q 'procd_set_param env DAE_LOCATION_ASSET' package/dae/daed/files/daed.init
grep -q 'reload_service' package/dae/daed/files/daed.init
! grep -q 'DAE_LOCATION_ASSET' package/dae/luci-app-daed/root/etc/init.d/luci_daed
DAED_MK=package/dae/daed/Makefile
python3 - "$DAED_MK" "$DAE_REPO" "$DAE_SHA" "$DAE_SRC" <<'PYEOF'
import pathlib, re, sys
mk, repo, sha = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
dae_src = pathlib.Path(sys.argv[4])
t = mk.read_text()
old_clone = "git clone https://github.com/daeuniverse/dae $(PKG_BUILD_DIR)/dae-core"
new_clone = f"git clone https://github.com/{repo}.git $(PKG_BUILD_DIR)/dae-core"
assert old_clone in t, "dae-core clone line not found; upstream Makefile changed"
t = t.replace(old_clone, new_clone)
old_co = "git -C $(PKG_BUILD_DIR)/dae-core checkout $(CORE_HASH_SHORT)"
new_co = f"git -C $(PKG_BUILD_DIR)/dae-core checkout {sha}"
assert old_co in t, "dae-core checkout line not found; upstream Makefile changed"
t = t.replace(old_co, new_co)
old_exp = "GOEXPERIMENT=newinliner,simd"
new_exp = "GOEXPERIMENT=newinliner,simd,heapminimum512kib,randomizedheapbase64"
assert old_exp in t, "GOEXPERIMENT line not found"
t = t.replace(old_exp, new_exp)
# AppVersion 里的 core 标识同步为 kdae SHA，别再显示旧 core-5db27a0
old_ver = "CORE_VERSION:=core-5db27a0"
new_ver = f"CORE_VERSION:=core-{sha[:7]}"
assert old_ver in t, "CORE_VERSION line not found"
t = t.replace(old_ver, new_ver)
# run #5 根因：Go 的 replace 只在主模块生效，依赖（dae-core）go.mod
# 里的 replace 被忽略。wing 自带旧 replace outbound=>olicesx/outbound
# sticky-ip(2026-04)，而 kdae 要求新 olicesx/quic-go(2026-12，MVS 抬升)
# 并已用新 outbound 的 protocol.ErrDomainResolution；旧 outbound 的
# pacer.go 又引用新 quic-go 已删的 congestion.InitialPacketSizeIPv4，
# Compile 直接 undefined。tidy 不会吸收 core 的 replace，必须把
# kdae go.mod 的全部 replace（outbound/quic-go/utls fork 钉版）同步进
# wing go.mod 再 tidy。下面从本次构建的 kdae 源码 go.mod 现读现生成
# go mod edit 命令，不硬编码版本，kdae 更新钉版自动跟随。
core_gomod = (dae_src / "go.mod").read_text()
replace_edits = []
in_block = False
for line in core_gomod.splitlines():
    s = line.strip()
    if s.startswith("//"):
        continue
    if s == "replace (":
        in_block = True
        continue
    if in_block and s == ")":
        in_block = False
        continue
    if s.startswith("replace "):
        s = s[len("replace "):].strip()
    elif not in_block:
        continue
    m = re.match(r"(\S+)(?:\s+(\S+))?\s*=>\s*(\S+)(?:\s+(\S+))?$", s)
    assert m, f"unparsable replace line in kdae go.mod: {line!r}"
    old, old_ver, new, new_ver = m.groups()
    assert new_ver and not new.startswith((".", "/")), \
        f"kdae replace {old} => {new} is a local path; cannot sync into wing"
    lhs = f"{old}@{old_ver}" if old_ver else old
    replace_edits.append(f"-replace={lhs}={new}@{new_ver}")
assert replace_edits, "no replace directives found in kdae go.mod"
sync_replaces = "go mod edit " + " ".join(replace_edits)
print(f"kdae replace sync into wing: {sync_replaces}")
# run #1 根因：wing go.mod 是 go 1.26、kdae 是 go 1.27.4，换 core 后必须
# tidy 抬升 wing 的 go 指令并重解依赖。但上游
# Build/Prepare 的 `go get -u=patch ; go mod tidy ;` 是分号串联、无
# set -e，且 PATH 里的 go 不是 staging 的 Go 1.27，tidy 失败被吞、
# .prepared stamp 照常生成；Build/Compile 的 go generate 又在 readonly
# 模式报 "updates to go.mod needed"，且同样被分号吞掉，最后
# golang-build.sh 才以 no Go files 报错。修法：
# 1) Prepare 的 tidy 失败只打 warning（host go 不可信，不作准）；
# 2) Compile 里 generate 前用 staging Go（PATH/GOTOOLCHAIN=local 已由
#    GO_*_CONFIG_VARS 设好）先 tidy + go list -m all 断言，wing 与
#    dae-core 都做，全链 && 让任一步失败直接 fail-fast。
old_prep_tidy = "\t\t\tgo get -u=patch ; \\\n\t\t\tgo mod tidy ; \\"
new_prep_tidy = ('\t\t\tgo get -u=patch && go mod tidy || '
                 'echo "::warning::prepare-time go mod tidy failed; '
                 'compile-time tidy with staging Go is authoritative" ; \\')
assert t.count(old_prep_tidy) == 2, f"prepare tidy lines: {t.count(old_prep_tidy)} != 2"
t = t.replace(old_prep_tidy, new_prep_tidy)
# run #7 根因：replace 同步后 wing 与 kdae core 的 Go API 不兼容，
# Compile 报 7 处 undefined（dialer.NewFromLink、ControlPlane.
# ListenAndServe、netutils.FallbackDns、control.NewControlPlane、
# control.SnapshotRuntimeStats、DefaultUdpEndpointPool.Count、
# daeConfig.FunctionOrStringToFunction）。kdae 都有等价新 API
# （NewFromLinkContext、Listen+Serve、ctor 内建 SystemDNSResolver、
# NewControlPlaneWithContextOptions+InheritedBpf、ctl.
# SnapshotRuntimeStats(window,max)、ParseFunctionOrString），
# olicesx 无 dae-wing fork，只能在 Compile 前给 wing 打兼容补丁。
# 补丁脚本写到 daed 包目录，Compile 里 tidy/generate 前 && 串联执行，
# 每条替换带断言（已打过则跳过，幂等），上游 wing 改版会当场 fail-fast。
compat_py = r'''
import pathlib, sys
wing = pathlib.Path(sys.argv[1])
# (file, old, new); new == "" means delete old (idempotent by absence)
edits = [
    ("db/node_utils.go",
     'import (\n\t"strings"',
     'import (\n\t"context"\n\t"strings"'),
    ("db/node_utils.go",
     "dialer.NewFromLink(&dialer.GlobalOption{",
     "dialer.NewFromLinkContext(context.Background(), &dialer.GlobalOption{"),
    ("graphql/service/node/latency_mutation_utils.go",
     "dialer.NewFromLink(option,",
     "dialer.NewFromLinkContext(context.Background(), option,"),
    # run #8: kdae Dialer has no ProbeLatency (only the
    # LatencyProbeResult type remains); probe like upstream wing
    # HEAD does: TcpCheckOptionRaw.Option + HttpCheck per family.
    ("graphql/service/node/latency_mutation_utils.go",
     '\tdialer "github.com/daeuniverse/dae/component/outbound/dialer"\n'
     '\t"github.com/graph-gophers/graphql-go"\n',
     '\tdialer "github.com/daeuniverse/dae/component/outbound/dialer"\n'
     '\t"github.com/daeuniverse/outbound/netproxy"\n'
     '\t"github.com/graph-gophers/graphql-go"\n'),
    ("graphql/service/node/latency_mutation_utils.go",
     "\tresult, err := d.ProbeLatency()\n"
     "\tif err != nil {\n"
     "\t\tmsg := err.Error()\n"
     "\t\tresolver.MessageV = &msg\n"
     "\t\treturn resolver\n"
     "\t}\n",
     "\tresult := &dialer.LatencyProbeResult{CheckedAt: time.Now()}\n"
     "\tif opt, optErr := d.TcpCheckOptionRaw.Option(); optErr != nil {\n"
     "\t\tresult.Message = optErr.Error()\n"
     "\t} else {\n"
     "\t\tvar soMark uint32\n"
     "\t\tvar mptcp bool\n"
     "\t\tif network, parseErr := netproxy.ParseMagicNetwork("
     "d.TcpCheckOptionRaw.ResolverNetwork); parseErr == nil {\n"
     "\t\t\tsoMark = network.Mark\n"
     "\t\t\tmptcp = network.Mptcp\n"
     "\t\t}\n"
     "\t\tvar lastErr error\n"
     "\t\tfor _, family := range []struct {\n"
     "\t\t\tidx   int\n"
     "\t\t\tvalid bool\n"
     "\t\t}{{dialer.IdxTcp4, opt.Ip4.IsValid()}, "
     "{dialer.IdxTcp6, opt.Ip6.IsValid()}} {\n"
     "\t\t\tif !family.valid {\n"
     "\t\t\t\tcontinue\n"
     "\t\t\t}\n"
     "\t\t\tip := opt.Ip4\n"
     "\t\t\tif family.idx == dialer.IdxTcp6 {\n"
     "\t\t\t\tip = opt.Ip6\n"
     "\t\t\t}\n"
     "\t\t\tprobeCtx, cancel := context.WithTimeout("
     "context.Background(), 1500*time.Millisecond)\n"
     "\t\t\tstart := time.Now()\n"
     "\t\t\tok, probeErr := d.HttpCheck(probeCtx, family.idx, "
     "opt.Url, ip, opt.Method, soMark, mptcp)\n"
     "\t\t\tlatency := time.Since(start)\n"
     "\t\t\tcancel()\n"
     "\t\t\tif probeErr != nil {\n"
     "\t\t\t\tlastErr = probeErr\n"
     "\t\t\t}\n"
     "\t\t\tif !ok || probeErr != nil {\n"
     "\t\t\t\tcontinue\n"
     "\t\t\t}\n"
     "\t\t\tif !result.Alive || latency < result.Latency {\n"
     "\t\t\t\tresult.Alive = true\n"
     "\t\t\t\tresult.Latency = latency\n"
     "\t\t\t}\n"
     "\t\t}\n"
     "\t\tif !result.Alive {\n"
     "\t\t\tif lastErr != nil {\n"
     "\t\t\t\tresult.Message = lastErr.Error()\n"
     "\t\t\t} else {\n"
     "\t\t\t\tresult.Message = \"no latency result\"\n"
     "\t\t\t}\n"
     "\t\t}\n"
     "\t}\n"),
    ("dae/run.go",
     '\t"fmt"\n\t"net/netip"',
     '\t"context"\n\t"fmt"'),
    ("dae/run.go",
     '\t"github.com/daeuniverse/dae/common/netutils"\n',
     ""),
    ("dae/run.go",
     "\t\t\tif listener, err = c.ListenAndServe(readyChan, conf.Global.TproxyPort); err != nil {\n"
     "\t\t\t\tlog.Errorln(\"ListenAndServe:\", err)\n"
     "\t\t\t}\n",
     "\t\t\tif listener, err = c.Listen(conf.Global.TproxyPort); err == nil {\n"
     "\t\t\t\terr = c.Serve(readyChan, listener)\n"
     "\t\t\t}\n"
     "\t\t\tif err != nil {\n"
     "\t\t\t\tlog.Errorln(\"ListenAndServe:\", err)\n"
     "\t\t\t}\n"),
    # kdae ctor builds SystemDNSResolver from FallbackResolver itself
    ("dae/run.go",
     "\tnetutils.FallbackDns = netip.MustParseAddrPort(conf.Global.FallbackResolver)\n",
     ""),
    ("dae/run.go",
     "func newControlPlane(log *logrus.Logger, bpf interface{},",
     "func newControlPlane(log *logrus.Logger, bpf *control.InheritedBpf,"),
    ("dae/run.go",
     "\tc, err = control.NewControlPlane(\n\t\tlog,\n\t\tbpf,\n\t\tdnsCache,\n",
     "\tc, err = control.NewControlPlaneWithContextOptions(\n"
     "\t\tcontext.Background(),\n\t\tlog,\n\t\tdnsCache,\n"),
    ("dae/run.go",
     "\t\t&conf.Dns,\n\t\texternGeoDataDirs,\n\t)\n",
     "\t\t&conf.Dns,\n\t\texternGeoDataDirs,\n"
     "\t\tcontrol.ControlPlaneBuildOptions{\n"
     "\t\t\tIsReload:     bpf != nil,\n"
     "\t\t\tInheritedBpf: bpf,\n"
     "\t\t},\n\t)\n"),
    ("dae/runtime.go",
     '\t"github.com/daeuniverse/dae/control"\n',
     ""),
    ("dae/runtime.go",
     "\tactiveTCPConnections := 0\n"
     "\tctl, err := ControlPlane()\n"
     "\tif err != nil {\n"
     "\t\tif !errors.Is(err, ErrControlPlaneNotInit) {\n"
     "\t\t\treturn nil, err\n"
     "\t\t}\n"
     "\t} else {\n"
     "\t\tactiveTCPConnections = ctl.ActiveTCPConnections()\n"
     "\t}\n"
     "\n"
     "\tsnapshot := control.SnapshotRuntimeStats(activeTCPConnections, "
     "control.DefaultUdpEndpointPool.Count(), windowSec, maxPoints)\n",
     "\tctl, err := ControlPlane()\n"
     "\tif err != nil && !errors.Is(err, ErrControlPlaneNotInit) {\n"
     "\t\treturn nil, err\n"
     "\t}\n"
     "\n"
     "\tsnapshot := ctl.SnapshotRuntimeStats(windowSec, maxPoints)\n"),
    ("dae/utils.go",
     "\tf := daeConfig.FunctionOrStringToFunction(routing.Fallback)\n"
     "\toutbounds = append(outbounds, f.Name)\n",
     "\tif f, err := daeConfig.ParseFunctionOrString(routing.Fallback); "
     "err == nil && f != nil {\n"
     "\t\toutbounds = append(outbounds, f.Name)\n"
     "\t}\n"),
]
for rel, old, new in edits:
    p = wing / rel
    t = p.read_text()
    if old in t:
        assert t.count(old) == 1, f"{rel}: {t.count(old)} matches for {old[:60]!r}"
        p.write_text(t.replace(old, new))
        print(f"kdae-wing-compat: patched {rel}: {old.splitlines()[0][:70]}")
    elif new and new in t:
        print(f"kdae-wing-compat: already patched {rel}")
    elif not new:
        print(f"kdae-wing-compat: already removed in {rel}: {old.splitlines()[0][:70]}")
    else:
        raise SystemExit(f"kdae-wing-compat: pattern not found in {rel}: {old[:80]!r}")
print("kdae-wing-compat: all wing API adaptations applied")
'''

core_patch_py = r'''
import pathlib, sys
core = pathlib.Path(sys.argv[1])
f = core / "control/netns_utils.go"
t = f.read_text()
old = """func (ns *DaeNetns) supportsNetkit() bool {
\tif ns.kernelVersion == nil {"""
new = """func (ns *DaeNetns) supportsNetkit() bool {
\tif os.Getenv("DAE_DISABLE_NETKIT") == "1" {
\t\treturn false
\t}
\tif ns.kernelVersion == nil {"""
if old in t:
    assert t.count(old) == 1
    f.write_text(t.replace(old, new))
    print("kdae-core-patch: supportsNetkit honors DAE_DISABLE_NETKIT")
elif new in t:
    print("kdae-core-patch: already patched")
else:
    raise SystemExit("kdae-core-patch: supportsNetkit shape not found")
'''
(mk.parent / "kdae-core-patch.py").write_text(core_patch_py)
print("wrote kdae-core-patch.py")
compat_path = mk.parent / "kdae-wing-compat.py"
compat_path.write_text(compat_py)
print(f"wrote {compat_path}")
old_gen = "\t\tgo generate ./... ; \\\n\t\tcd dae-core ; \\"
new_gen = ('\t\tpython3 $(CURDIR)/kdae-wing-compat.py . && \\\n'
           '\t\t(cd dae-core && python3 $(CURDIR)/kdae-core-patch.py . && GOFLAGS="-mod=mod" go mod tidy && '
           'go list -m all > /dev/null) && \\\n'
           f'\t\t{sync_replaces} && \\\n'
           '\t\tGOFLAGS="-mod=mod" go mod tidy && go list -m all > /dev/null && \\\n'
           '\t\tgo generate ./... && \\\n'
           '\t\tcd dae-core ; \\')
assert old_gen in t, "compile go generate line not found"
t = t.replace(old_gen, new_gen)
old_bpf_gen = ("\t\tgo generate ./control/control.go ; \\\n"
               "\t\tgo generate ./trace/trace.go ; \\")
new_bpf_gen = ("\t\tgo generate ./control/control.go && \\\n"
               "\t\tgo generate ./trace/trace.go ; \\")
assert old_bpf_gen in t, "dae-core bpf generate lines not found"
t = t.replace(old_bpf_gen, new_bpf_gen)
# run #2 根因：WebUI 没进 webrender/web，Go embed 报
# "pattern web: cannot embed directory web: contains no embeddable files"。
# 上游 Prepare 的 node/pnpm/WebUI 段同样全分号吞错：任一步失败，
# .prepared stamp 照常生成、空 web 目录拖到 Compile 才爆。且
# `npm install -g pnpm` 装最新版 pnpm（run #2 时已是 12.x），与 daed
# 前端 package.json 的 packageManager=pnpm@10.24.0 及 pnpm-lock.yaml
# 不一致，CI 下 frozen-lockfile 安装极易失败被吞。修法：钉死
# pnpm@10.24.0、HUSKY=0 跳过无 .git 的 husky prepare、pnpm
# install/build 与 dist 断言 && 串联、cp 后断言 index.html、
# Prepare 最后一行断言 webrender/web 有 index.html(.gz)，
# 让 WebUI 失败在 Prepare 当场 fail-fast 而不是 Compile。
# run #3 根因：上游 daed 前端 pnpm-lock.yaml 与 package.json 的
# catalog: specifier 不一致（@graphql-codegen/cli lockfile 记 7.1.3、
# manifest 记 catalog:，而 catalog 里正是 7.1.3），--frozen-lockfile
# （CI 默认也是 true）直接 ERR_PNPM_OUTDATED_LOCKFILE 拒绝安装。
# 改 --no-frozen-lockfile 让 pnpm 在一次性 build_dir 里按 catalog
# 重写 lockfile specifier 后安装同版本；dist 断言仍 && 串联兜底。
old_npm = "\t\tnpm install -g pnpm ; \\"
new_npm = ("\t\ttest -x $(DAED_BUILD_DIR)/.node_tmp/bin/node && "
           "npm install -g pnpm@10.24.0 && pnpm --version ; \\")
assert t.count(old_npm) == 1, f"npm pnpm line: {t.count(old_npm)} != 1"
t = t.replace(old_npm, new_npm)
old_pnpm = ("\t\t\tpnpm install ; \\\n"
            "\t\t\tpnpm build --filter daed ; \\")
new_pnpm = ("\t\t\tHUSKY=0 pnpm install --no-frozen-lockfile && \\\n"
            "\t\t\tpnpm build --filter daed && \\\n"
            "\t\t\ttest -f apps/web/dist/index.html ; \\")
assert t.count(old_pnpm) == 1, f"pnpm install/build lines: {t.count(old_pnpm)} != 1"
t = t.replace(old_pnpm, new_pnpm)
old_cp = "\t\tcp -rf $(DAED_BUILD_DIR)/apps/web/dist/* $(PKG_BUILD_DIR)/webrender/web ; \\"
new_cp = (old_cp[:-3] + " && \\\n"
          "\t\ttest -f $(PKG_BUILD_DIR)/webrender/web/index.html ; \\")
assert t.count(old_cp) == 1, f"cp dist line: {t.count(old_cp)} != 1"
t = t.replace(old_cp, new_cp)
old_tail = "\t\trm -rf $(DAED_BUILD_DIR)/.node_tmp ; \\\n\t)"
new_tail = ("\t\trm -rf $(DAED_BUILD_DIR)/.node_tmp ; \\\n"
            "\t\ttest -f $(PKG_BUILD_DIR)/webrender/web/index.html -o "
            "-f $(PKG_BUILD_DIR)/webrender/web/index.html.gz \\\n\t)")
assert t.count(old_tail) == 1, f"prepare tail: {t.count(old_tail)} != 1"
t = t.replace(old_tail, new_tail)
mk.write_text(t)
print(f"patched {mk}: dae-core -> {repo}@{sha}, GOEXPERIMENT synced to kdae, "
      "compile-time go mod tidy + assert injected")
PYEOF
grep -E 'dae-core|GOEXPERIMENT' "$DAED_MK" | head -6
# 断言注入版生效且 core 已指向 kdae，防 feed 遮蔽/补丁没打上
grep -q "github.com/${DAE_REPO}.git" "$DAED_MK"
grep -q "checkout ${DAE_SHA}" "$DAED_MK"
# compile-time tidy 注入必须在（run #1: prepare tidy 失败被分号吞掉）
grep -q 'GOFLAGS="-mod=mod" go mod tidy && go list -m all' "$DAED_MK"
# wing API 兼容补丁注入必须在（run #7: wing 与 kdae core API 不兼容
# 7 处 undefined，Compile 前打补丁，脚本文件与调用行缺一不可）
grep -q 'kdae-wing-compat.py' "$DAED_MK"
test -f "$(dirname "$DAED_MK")/kdae-wing-compat.py"
# kdae replace 同步注入必须在（run #5: 依赖的 replace 被 Go 忽略，
# wing 旧 outbound + 新 quic-go 混搭 undefined；run #6: 断言误写成
# outbound 必须是 go mod edit 后第一个 replace，实际顺序随 kdae
# go.mod 为 quic-go/utls/outbound，grep 不匹配 set -e 杀掉 prepare。
# 断言只查 outbound replace 存在，不假设顺序。）
grep -q 'go mod edit -replace=' "$DAED_MK"
grep -q -- '-replace=github.com/daeuniverse/outbound=' "$DAED_MK"
# WebUI 钉版+断言注入必须在（run #2: pnpm 最新版与 lockfile 不一致、
# 失败被分号吞掉，webrender/web 为空拖到 Compile 才 embed 报错）
grep -q 'npm install -g pnpm@10.24.0' "$DAED_MK"
grep -q 'pnpm install --no-frozen-lockfile' "$DAED_MK"
grep -q 'test -f $(PKG_BUILD_DIR)/webrender/web/index.html' "$DAED_MK"

# --- Kernel fragment: fxfall config-7.3 默认 DEBUG_INFO=y 但 BTF 未开 ---
# dae 是 CO-RE eBPF，没有 BTF 直接起不来。种子 CONFIG_KERNEL_* 与
# fragment 双写，kernel compile 后 verify-kernel.sh 查生成结果。
# NET_SCH_INGRESS/NET_CLS_BPF/VETH 必须保持 =m（dae check_kernel 只认
# .ko 模块文件，上游改 =y 时强制回 =m 后断言，不裸断言杀 rerun）。
set_kernel_symbol() {
  local file="$1" sym="$2" val="$3"
  if grep -qE "^(# )?${sym}(=| is not set)" "$file"; then
    if [ "$val" = "n" ]; then sed -i -E "s@^(# )?${sym}(=.*| is not set)@# ${sym} is not set@" "$file"
    else sed -i -E "s@^(# )?${sym}(=.*| is not set)@${sym}=${val}@" "$file"; fi
  elif [ "$val" = "n" ]; then echo "# ${sym} is not set" >> "$file"
  else echo "${sym}=${val}" >> "$file"; fi
}
shopt -s nullglob
kernel_configs=(target/linux/zte/config-* target/linux/zte/*/config-*)
[ "${#kernel_configs[@]}" -gt 0 ] || { echo "::error::no zte kernel config fragment found"; exit 1; }
for f in "${kernel_configs[@]}"; do
  [ -f "$f" ] || continue
  echo "kernel fragment: $f"
  for sym in CONFIG_BPF CONFIG_BPF_SYSCALL CONFIG_BPF_JIT CONFIG_CGROUP_BPF \
             CONFIG_CGROUPS CONFIG_XDP_SOCKETS CONFIG_NET_SCHED \
             CONFIG_NET_CLS_ACT CONFIG_NET_INGRESS CONFIG_NET_EGRESS \
             CONFIG_NET_NS CONFIG_BPF_EVENTS \
             CONFIG_DEBUG_INFO CONFIG_DEBUG_INFO_BTF \
             CONFIG_FUNCTION_TRACER CONFIG_DYNAMIC_FTRACE; do
    set_kernel_symbol "$f" "$sym" y
  done
  for sym in CONFIG_NET_SCH_INGRESS CONFIG_NET_CLS_BPF CONFIG_VETH; do
    set_kernel_symbol "$f" "$sym" m
  done
  set_kernel_symbol "$f" CONFIG_DEBUG_INFO_REDUCED n
done
grep -qsx 'CONFIG_DEBUG_INFO_BTF=y' "${kernel_configs[@]}" || {
  echo "::error::BTF fragment edit failed"; exit 1; }
grep -qsx 'CONFIG_NET_SCH_INGRESS=m' "${kernel_configs[@]}" || {
  echo "::error::NET_SCH_INGRESS=m fragment edit failed"; exit 1; }
# --- Files overlay: bpffs 开机挂载 + (可选) 关闭 flow offload ---
mkdir -p files; cp -a "$OVERLAY_DIR/." files/
chmod +x files/etc/init.d/bpffs 2>/dev/null || true
if [ "${DISABLE_FLOW_OFFLOAD:-true}" = "true" ]; then
  chmod +x files/etc/uci-defaults/99-daed-flow-offload 2>/dev/null || true
  echo "overlay: bpffs init + disable flow_offloading on first boot"
else
  rm -f files/etc/uci-defaults/99-daed-flow-offload
  echo "overlay: bpffs init only; flow offloading left at source default"
fi
# --- Config seed + defconfig + assertions ---
cp "$CONFIG_SEED" .config
make defconfig
fail=0
for sym in CONFIG_TARGET_zte CONFIG_TARGET_zte_zx279133 \
  CONFIG_TARGET_MULTI_PROFILE CONFIG_TARGET_PER_DEVICE_ROOTFS \
  CONFIG_TARGET_DEVICE_zte_zx279133_DEVICE_zte_g7615 \
  CONFIG_TARGET_DEVICE_zte_zx279133_DEVICE_zte_g7615v2 \
  CONFIG_IB CONFIG_IB_STANDALONE CONFIG_DEVEL CONFIG_CCACHE \
  CONFIG_PACKAGE_luci CONFIG_PACKAGE_daed CONFIG_PACKAGE_luci-app-daed \
  CONFIG_DAED_USE_KERNEL_BTF CONFIG_KERNEL_DEBUG_INFO_BTF \
  CONFIG_KERNEL_XDP_SOCKETS \
  CONFIG_PACKAGE_dnsmasq-full CONFIG_PACKAGE_firewall4 CONFIG_PACKAGE_ip-full; do
  grep -qx "${sym}=y" .config || { echo "::error::${sym}=y dropped by defconfig"; grep -E "^#? ?${sym}(=| is not set)" .config || true; fail=1; }
done
# daed/luci-app-daed 依赖与 PON/FTTR 至少 =m 进 IB 包仓库供打包选入；
# DEVICE_PACKAGES 的 =m 包不在 generic manifest，defconfig 后就断言
for sym in CONFIG_PACKAGE_ca-bundle CONFIG_PACKAGE_v2ray-geoip \
  CONFIG_PACKAGE_v2ray-geosite CONFIG_PACKAGE_zoneinfo-asia \
  CONFIG_PACKAGE_luci-compat CONFIG_PACKAGE_kmod-sched-core \
  CONFIG_PACKAGE_kmod-sched-bpf CONFIG_PACKAGE_kmod-veth \
  CONFIG_PACKAGE_zte-pon-tools CONFIG_PACKAGE_luci-app-zte-pon \
  CONFIG_PACKAGE_zte-fttrd CONFIG_PACKAGE_luci-app-zte-fttr; do
  grep -qE "^${sym}=[ym]$" .config || { echo "::error::${sym} not selected (missing from IB repo)"; grep -E "^#? ?${sym}(=| is not set)" .config || true; fail=1; }
done
# 冲突对/不需要的核心：defconfig 不报错，rootfs 组装 apk 才失败
for sym in CONFIG_PACKAGE_dnsmasq CONFIG_PACKAGE_firewall CONFIG_PACKAGE_ip-tiny \
  CONFIG_PACKAGE_honk CONFIG_PACKAGE_luci-app-honk CONFIG_PACKAGE_dae \
  CONFIG_PACKAGE_mihomo CONFIG_PACKAGE_sing-box; do
  if grep -qx "${sym}=y" .config; then echo "::error::${sym}=y conflict/unwanted"; fail=1; fi
done
[ "$fail" -eq 0 ] || exit 1
./scripts/diffconfig.sh > "$META_DIR/diffconfig.txt" || true
cp .config "$META_DIR/defconfig.config"
echo "prepare OK: dual profile + IB + daed(kdae core)/luci-app-daed + BTF + Go1.27"
