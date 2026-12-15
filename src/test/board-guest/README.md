# 主板客户机验收

客户机输出的 `DISK` 行保留七列。直连根总线的 SATA 控制器在桥设备 ID 列使用 `-`，验收时按主板定义核对控制器的 PCI 地址。经桥连接的设备仍须提供桥设备 ID。更新 `init` 后应重新构建 initrd，再采集盘位记录。

矩阵结束后自动交叉检查不同接盘场景的拓扑、机型、温度及来电自启寄存器。已有完整记录时，可从工作区根目录运行 `python3 fygo_qemu-server/src/test/board-guest/crosscheck.py machine dist/board-storage.json dist/board-runtime.json`。空映射只验证未枚举到数据盘，不能证明物理盘位接线。

在独立的 Proxmox VE Docker 测试容器中运行，传入 /dev/kvm。此套件会创建专用的运行目录并写入测试配置，不能在生产节点运行。

- 工作区只读挂载到 /src，原始 libtrim_machine 源码只读挂载到 /libtrim。
- 将当前后端源码按 Linux 文件模式导出到 /fygo_qemu-server。编译的 QEMU 位于 /qemu/build/qemu-system-x86_64，固件目录为 /usr/share/kvm。
- /kernel 中解包一个 Debian amd64 内核及 busybox-static，保留 usr 合并布局的 lib 链接，运行 depmod -b /kernel 对应内核版本。容器需要 gcc、kmod、cpio、xz、Python 3 和后端测试依赖。
- 在新容器中执行 bash /src/fygo_qemu-server/src/test/board-guest/matrix.sh。输出为 /matrix.json、/runtime.json 和 /res 中的逐机原始记录。JOBS 设置并发数。
- 默认档案来自 /src/machine。盘位核对使用原始匹配字段和物理位置顺序，忽略生成的 pve 对照字段。在线接入后逐盘核对序列号、PCI 路径、控制器、ATA 口及原始库识别的盘位，移除后核对枚举清空。PVE 命令来自 cfg2cmd 的模拟环境，去掉宿主服务参数和独立 QEMU 不支持的 +pve0 后缀。
- EC、GPIO、传感器和事件通过后端 Hardware::request 访问实际 QMP。满盘关机前修改风扇输入，在部分接盘的新进程中复查初始输入和事件序号。保存恢复检查在两个独立 QEMU 进程间完成。核对可选主板与可识别的 x86 档案集合相同，检查每款机型的客户机 SMBIOS 和 CPU 组合没有重复。测试不涉及物理断电或 PWM 到转速的联动。
