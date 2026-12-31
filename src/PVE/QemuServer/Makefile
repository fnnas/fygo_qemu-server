DESTDIR=
PREFIX=/usr
PERLDIR=$(PREFIX)/share/perl5

SOURCES=Agent.pm	\
	GroupPolicy.pm	\
	Hardware.pm	\
	BoardChip.pm	\
	Board.pm	\
	ScriptDisk.pm	\
	Battery.pm	\
	Blockdev.pm	\
	BlockJob.pm	\
	Cfg2Cmd.pm	\
	CGroup.pm	\
	Cloudinit.pm	\
	CPUConfig.pm	\
	CPUFlags.pm	\
	DBusVMState.pm	\
	DiskHealth.pm	\
	DiskLayout.pm	\
	Drive.pm	\
	DriveDevice.pm	\
	EMMC.pm		\
	Helpers.pm	\
	ImportDisk.pm	\
	Machine.pm	\
	Memory.pm	\
	MetaInfo.pm	\
	Monitor.pm	\
	Network.pm	\
	NVMe.pm		\
	OVMF.pm		\
	PCI.pm		\
	QemuImage.pm	\
	QMPHelpers.pm	\
	QSD.pm		\
	RNG.pm		\
	SDCard.pm	\
	RunState.pm	\
	StateFile.pm	\
	Wireless.pm	\
	Thunderbolt/DockAccess.pm	\
	Thunderbolt/Peer.pm	\
	Thunderbolt.pm	\
	UPS.pm		\
	USB.pm		\
	Virtiofs.pm	\
	VolumeChain.pm

.PHONY: install
install: $(SOURCES)
	for i in $(SOURCES); do install -D -m 0644 $$i $(DESTDIR)$(PERLDIR)/PVE/QemuServer/$$i; done
	$(MAKE) -C Cfg2Cmd install
	$(MAKE) -C PCI install
