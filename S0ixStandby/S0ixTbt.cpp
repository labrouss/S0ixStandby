// S0ixTbt.cpp — integrated Thunderbolt (Ice Lake and later) around Deep Idle.
//
// The integrated Thunderbolt controller (NHI) has no macOS driver on these
// machines. On the EliteBook 840 G8 the package stays at PC3 with a dock and
// at PC8 after unplugging it, until a reboot. The first guess was the
// controller's firmware connection manager, kept up by its FORCE_POWER bit
// (Linux, before s2idle with nothing connected, drivers/thunderbolt/
// nhi_ops.c icl_nhi_suspend: LC mailbox PREPARE_FOR_RESET, wait for DONE,
// clear FORCE_POWER; at resume FORCE_POWER again and wait for FW_READY).
// -s0ixtbtdiag showed the firmware already off after unplugging there.
//
// -s0ixtbtdiag  read only: the controller's vendor registers, D-state and the
//               Thunderbolt root ports' links at the sleep action and the wake.
// -s0ixtbtpm    the Linux sequence at the Deep Idle sleep action, only when no
//               Thunderbolt root port has a link (nothing connected); undone
//               first thing at the wake action. Does nothing for that sleep if
//               the firmware doesn't confirm. After a dock session the
//               firmware stops by itself (FW_READY 0, FORCE_POWER 0), but not
//               cleanly: the package stays at PC8 until a reboot (EliteBook
//               840 G8). The sign of it is a Type-C port that still reports
//               HPD from Thunderbolt in the IOM with nothing connected. Then
//               the firmware is started (FORCE_POWER, wait for FW_READY, as
//               Linux at every resume) and stopped with the same sequence.
//               840 G8: PC10 in 4 of 5 runs on one day, then PC8 in all of
//               ~260 rounds the next, so it is not a reliable fix and the PC8
//               case is still open. The HPD itself stays.
// -s0ixtcssrtd3 experimental: the firmware's own Type-C Thunderbolt group
//               power resources (Intel TcssSsdt: TBT0 = DMA0 + root ports
//               0/1, TBT1 = DMA1 + root ports 2/3) _OFF at the Deep Idle
//               sleep action, only when no Thunderbolt root port has a link;
//               _ON first thing at the wake action. _OFF puts the DMA into
//               RTD3 and the root port links into L2/L3 (TG0F / TG1F), what
//               Windows / Linux do for an idle port through _PR0 / _PR3;
//               macOS has no ACPI power resource handling, so after a dock
//               session the links stay up (840 G8: PC8 until reboot).
//
// Controllers by Intel device ID (Linux icl_nhi_ops), root ports as the PCIe
// bridges at 00:07.x (the TCSS root ports from Ice Lake on). Everything here
// is config space on bus 0: no PCIe link is woken by it.
//
// 0.12.0, with -s0ixtbtdiag: also the IOM (the CPU's Type-C port manager)
// port status, read only, as Linux drivers/usb/typec/mux/intel_pmc_mux.c:
// the IOM ACPI device's first memory resource, one 32-bit register per
// Type-C port (at most 4) at a per-platform offset. Bit 31 connected, bits
// 9:6 activity (USB / DP / TBT / alt mode), bits 13:12 HPD, bit 14 HPD from
// TBT, bit 10 UFP. Shows whether a port still reports an activity after the
// dock is unplugged (EliteBook 840 G8: PC8 after a dock session until reboot).
// Firmware without an IOM device (HP EliteBook 840 G8) has it in Intel's
// TcssSsdt instead: methods IOMA (REGBAR) and PIDS (IOM offset) on the PCI
// root, IOM +0x40 TD3C (bit 15, "TCSS in D3cold" request), TACK (bit 16),
// DPOF (bit 17), and a power resource D3C whose _OFF (TCOF) puts the TCSS
// into D3cold and whose _ON (TCON) takes it out. macOS has no ACPI power
// resource handling, so nobody calls D3C._OFF. Read here: TD3C / TACK / DPOF
// at the sleep action, the wake and awake.

#include "S0ixStandby.hpp"
#include <IOKit/IOLib.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <IOKit/acpi/IOACPIPlatformDevice.h>
#include <pexpert/pexpert.h>

#define LOG(fmt, ...)  s0ixLog(fmt, ##__VA_ARGS__)

static const uint32_t kSleepTypeDeepIdle = 7;

static bool tbtBootArg(const char *name)
{
	int dummy = 0;
	return PE_parse_boot_argn(name, &dummy, sizeof(dummy));
}

// Vendor-specific config registers (Linux nhi_regs.h)
static const uint8_t kVsCap9  = 0xC8;   // bit 31 FW_READY
static const uint8_t kVsCap18 = 0xEC;   // bit 0 mailbox DONE
static const uint8_t kVsCap19 = 0xF0;   // bit 0 VALID, bits 7:1 command
static const uint8_t kVsCap22 = 0xFC;   // bit 1 FORCE_POWER, bits 31:24 DMA delay
static const uint32_t kFwReady = 1u << 31, kMbxDone = 1u << 0, kMbxValid = 1u << 0, kForcePower = 1u << 1;
static const uint32_t kLcPrepareForReset = 0x21;

static inline void snAdd(size_t &n, size_t cap, int r)
{
	if (r <= 0 || cap == 0 || n >= cap) return;
	size_t add = (size_t)r;
	n = (add < cap - n) ? (n + add) : (cap - 1);
}

static uint32_t iomCtlRead(IOMemoryMap *m);

// A Type-C port that isn't connected but still has HPD state from Thunderbolt
// (IOM bit 14 HPD source TBT, or bits 13:12 HPD status), as left by the
// dock's DP tunnel once the controller firmware has stopped (840 G8).
static bool iomHpdStale(const uint32_t v[4])
{
	for (int p = 0; p < 4; p++) {
		if (v[p] == 0xFFFFFFFF || ((v[p] >> 31) & 1)) continue;
		if (((v[p] >> 14) & 1) || ((v[p] >> 12) & 3)) return true;
	}
	return false;
}

bool s0ixIsTbtNhi(uint16_t did)
{
	switch (did) {
	case 0x8A17: case 0x8A0D:            // Ice Lake
	case 0x9A1B: case 0x9A1D:            // Tiger Lake-LP
	case 0x9A1F: case 0x9A21:            // Tiger Lake-H
	case 0x463E: case 0x466D:            // Alder Lake
	case 0xA73E: case 0xA76D:            // Raptor Lake
	case 0x7EB2: case 0x7EC2: case 0x7EC3:   // Meteor Lake
		return true;
	default:
		return false;
	}
}

void S0ixStandby::setupTbt()
{
	tbtDiag = tbtBootArg("-s0ixtbtdiag");
	tbtPm = tbtBootArg("-s0ixtbtpm");
	tcssRtd3 = tbtBootArg("-s0ixtcssrtd3");
	if (tcssRtd3) setProperty("TCSS RTD3", "on (-s0ixtcssrtd3): looking for the TBT0 / TBT1 power resources");
	if (!tbtDiag && !tbtPm) return;
	// At start the PCI functions aren't registered yet (getMatchingServices
	// finds none): the search runs from the setup timer (tbtFind).
	setProperty("TBT", tbtPm ? "on (-s0ixtbtpm): looking for the Thunderbolt controller"
	                         : "read only (-s0ixtbtdiag): looking for the Thunderbolt controller");
}

void S0ixStandby::tbtFind()
{
	if (tbtSearched) return;
	OSDictionary *match = serviceMatching("IOPCIDevice");
	OSIterator *it = match ? getMatchingServices(match) : nullptr;
	OSSafeReleaseNULL(match);
	if (!it) return;   // nothing registered yet: the next timer tick tries again
	tbtSearched = true;
	IOPCIDevice *xhciCand[kMaxTbt] {};
	uint32_t xhciCandCount = 0;
	while (OSObject *o = it->getNextObject()) {
		IOPCIDevice *dev = OSDynamicCast(IOPCIDevice, o);
		if (!dev || dev->getBusNumber() != 0) continue;
		uint32_t id = dev->configRead32(kIOPCIConfigVendorID);
		if ((id & 0xFFFF) != 0x8086) continue;
		uint16_t did = (uint16_t)(id >> 16);
		uint32_t cls = dev->configRead32(kIOPCIConfigClassCode) >> 8;
		if (cls == 0x0C0330 && xhciCandCount < kMaxTbt) xhciCand[xhciCandCount++] = dev;   // matched to an NHI below
		if (s0ixIsTbtNhi(did) && tbtNhiCount < kMaxTbt) {
			char drv[40];
			if (tbtDriverName(dev, drv, sizeof(drv))) {   // a driver owns it (e.g. OpenUSB4): leave alone
				size_t o = strlen(tbtOwner);
				snprintf(tbtOwner + o, sizeof(tbtOwner) - o, "%sNHI 00:%02x.%x by %s", o ? ", " : "",
				         dev->getDeviceNumber(), dev->getFunctionNumber(), drv);
				if (tbtOwnedCount < kMaxTbt) { dev->retain(); tbtOwnedDev[tbtOwnedCount++] = dev; }
				continue;
			}
			UInt8 pm = 0;
			dev->findPCICapability(kIOPCIPowerManagementCapability, &pm);
			dev->retain();
			tbtNhi[tbtNhiCount].dev = dev;
			tbtNhi[tbtNhiCount].pmCap = pm;
			tbtNhi[tbtNhiCount].did = did;
			tbtNhi[tbtNhiCount].slot = (uint8_t)((dev->getDeviceNumber() << 3) | dev->getFunctionNumber());
			tbtNhiCount++;
		} else if (dev->getDeviceNumber() == 7 && (cls >> 8) == 0x0604 && tbtRpCount < kMaxTbt) {
			UInt8 pcie = 0;
			if (!dev->findPCICapability(kIOPCIPCIExpressCapability, &pcie) || !pcie) continue;
			dev->retain();
			tbtRp[tbtRpCount].dev = dev;
			tbtRp[tbtRpCount].pcieCap = pcie;
			tbtRp[tbtRpCount].did = did;
			tbtRp[tbtRpCount].slot = (uint8_t)((dev->getDeviceNumber() << 3) | dev->getFunctionNumber());
			tbtRpCount++;
		}
	}
	// The TCSS xHCI shares its PCI device number with an NHI (Ice Lake and later).
	for (uint32_t x = 0; x < xhciCandCount && !tcssXhci; x++) {
		uint8_t dn = xhciCand[x]->getDeviceNumber();
		bool sib = false;
		for (uint32_t i = 0; i < tbtNhiCount; i++) sib |= (tbtNhi[i].slot >> 3) == dn;
		for (uint32_t i = 0; i < tbtOwnedCount; i++) sib |= tbtOwnedDev[i]->getDeviceNumber() == dn;
		if (sib) { xhciCand[x]->retain(); tcssXhci = xhciCand[x]; }
	}
	it->release();
	xhciBootSnap();   // -s0ixtbtdiag: the TCSS xHCI before any dock use, normally
	char b[200];
	bool wantTbt = tbtDiag || tbtPm;   // -s0ixtcssrtd3 alone doesn't publish TBT
	if (!tbtNhiCount && tbtOwner[0]) {
		size_t n = 0;
		if (tbtPm) snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n,
		                 "-s0ixtbtpm off: the Thunderbolt controller is driven (%s), that driver handles its sleep", tbtOwner));
		else snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "read only (-s0ixtbtdiag): controller driven (%s), not read", tbtOwner));
		tbtPm = false;
		if (tbtDiag || tbtRpCount) {
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ";%s root ports", tbtRpCount ? "" : " no"));
			for (uint32_t i = 0; i < tbtRpCount; i++)
				snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, " 00:%02x.%x", tbtRp[i].slot >> 3, tbtRp[i].slot & 7));
		}
	} else if (!tbtNhiCount) {
		snprintf(b, sizeof(b), "%s on, but no unbound Intel Thunderbolt controller (NHI) on bus 0", tbtPm ? "-s0ixtbtpm" : "-s0ixtbtdiag");
		tbtPm = false;
	} else {
		size_t n = 0;
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "%s:", tbtPm ? "on (-s0ixtbtpm)" : "read only (-s0ixtbtdiag)"));
		for (uint32_t i = 0; i < tbtNhiCount; i++)
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, " NHI 00:%02x.%x %04x", tbtNhi[i].slot >> 3, tbtNhi[i].slot & 7, tbtNhi[i].did));
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ";%s root ports", tbtRpCount ? "" : " no"));
		for (uint32_t i = 0; i < tbtRpCount; i++)
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, " 00:%02x.%x", tbtRp[i].slot >> 3, tbtRp[i].slot & 7));
	}
	if (wantTbt) {
		setProperty("TBT", b);
		LOG("TBT %s", b);
	}
	if (tbtDiag || tbtPm || tcssRtd3) iomFind();   // -s0ixtcssrtd3: connected check and TD3C
	if (tcssRtd3) tcssFind();
}

// The driver bound to a PCI function, if any (its class name, else "a driver").
bool S0ixStandby::tbtDriverName(IOPCIDevice *dev, char *out, size_t cap)
{
	IOService *c = dev ? dev->getClient() : nullptr;
	if (!c) return false;
	const char *n = c->getMetaClass() ? c->getMetaClass()->getClassName() : nullptr;
	snprintf(out, cap, "%s", n ? n : "a driver");
	return true;
}

// A Thunderbolt root port with something behind it: link up (DLLLA) or a
// device present in the slot.
bool S0ixStandby::tbtConnected()
{
	for (uint32_t i = 0; i < tbtRpCount; i++) {
		IOPCIDevice *d = tbtRp[i].dev;
		uint16_t lnksta = d->configRead16(tbtRp[i].pcieCap + 0x12);
		uint16_t sltsta = d->configRead16(tbtRp[i].pcieCap + 0x1A);
		if (lnksta != 0xFFFF && ((lnksta >> 13) & 1)) return true;
		if (sltsta != 0xFFFF && ((sltsta >> 6) & 1)) return true;
	}
	return false;
}

void S0ixStandby::tbtSnap(TbtSnap &s)
{
	s.valid = true;
	s.connected = tbtConnected();
	for (uint32_t i = 0; i < tbtNhiCount && i < kMaxTbt; i++) {
		IOPCIDevice *d = tbtNhi[i].dev;
		s.cap9[i] = d->configRead32(kVsCap9);
		s.cap22[i] = d->configRead32(kVsCap22);
		s.pmcsr[i] = tbtNhi[i].pmCap ? d->configRead16(tbtNhi[i].pmCap + 4) : 0xFFFF;
	}
	for (uint32_t i = 0; i < tbtRpCount && i < kMaxTbt; i++)
		s.lnksta[i] = tbtRp[i].dev->configRead16(tbtRp[i].pcieCap + 0x12);
	iomRead(s.iom);
	s.iomCtl = iomCtlRead(iomMap);
}

// ---------------------------------------------------------------------------
// IOM port status (read only)
// ---------------------------------------------------------------------------
// Linux iom_acpi_ids: HID, offset of the port status registers, register size
struct IomId { const char *hid; uint32_t off, stride; };
static const IomId kIomIds[] = {
	{"INTC1072", 0x560, 4},   // Tiger Lake
	{"INTC1079", 0x160, 4},   // Alder Lake
	{"INTC107A", 0x160, 4},   // Meteor Lake
	{"INTC10EA", 0x150, 8},   // Lunar Lake (64-bit: the low 32 bits are read)
};

void S0ixStandby::iomFind()
{
	if (iomSearched) return;
	iomSearched = true;
	const IORegistryPlane *plane = IORegistryEntry::getPlane("IOACPIPlane");
	IORegistryIterator *it = plane ? IORegistryIterator::iterateOver(plane, kIORegistryIterateRecursively) : nullptr;
	IOACPIPlatformDevice *dev = nullptr;
	const IomId *id = nullptr;
	while (it && !dev) {
		IORegistryEntry *e = it->getNextObject();
		if (!e) break;
		IOACPIPlatformDevice *d = OSDynamicCast(IOACPIPlatformDevice, e);
		if (!d) continue;
		for (const IomId &c : kIomIds) {
			OSString *hid = OSString::withCString(c.hid);
			bool m = hid && d->compareName(hid, nullptr);
			OSSafeReleaseNULL(hid);
			if (m) { dev = d; id = &c; break; }
		}
	}
	if (it) it->release();
	char b[200];
	if (dev) {
		IODeviceMemory *mem = dev->getDeviceMemoryWithIndex(0);
		uint64_t need = (uint64_t)id->off + (uint64_t)id->stride * kMaxTbt;
		if (!mem || mem->getLength() < need) {
			snprintf(b, sizeof(b), "%s found, but %s", id->hid, mem ? "its memory resource is too short" : "it has no memory resource");
			setProperty("TBT IOM", b);
			return;
		}
		iomMap = mem->map(kIOMapInhibitCache);
		iomOff = id->off;
		iomStride = id->stride;
		iomBase = mem->getPhysicalAddress();
		snprintf(iomHow, sizeof(iomHow), "%s (port status +0x%x)", id->hid, iomOff);
	} else {
		// No IOM device: Intel's TcssSsdt has IOMA (REGBAR) + PIDS (IOM offset)
		// as methods of the PCI root. Evaluated here, awake.
		it = plane ? IORegistryIterator::iterateOver(plane, kIORegistryIterateRecursively) : nullptr;
		while (it && !tcssDev) {
			IORegistryEntry *e = it->getNextObject();
			if (!e) break;
			IOACPIPlatformDevice *d = OSDynamicCast(IOACPIPlatformDevice, e);
			if (d && d->validateObject("IOMA") == kIOReturnSuccess && d->validateObject("PIDS") == kIOReturnSuccess) {
				d->retain();
				tcssDev = d;
			}
		}
		if (it) it->release();
		if (!tcssDev) {
			setProperty("TBT IOM", "no IOM device (INTC1072 / INTC1079 / INTC107A / INTC10EA) and no IOMA / PIDS methods (TcssSsdt) in ACPI");
			return;
		}
		UInt32 ioma = 0, pids = 0;
		OSObject *r = nullptr;
		uint64_t ioma64 = 0;
		// IOMA returns a 64-bit REGBAR: evaluate as an object to keep all bits
		if (tcssDev->evaluateObject("IOMA", &r) == kIOReturnSuccess) {
			if (OSNumber *n = OSDynamicCast(OSNumber, r)) ioma64 = n->unsigned64BitValue();
		} else if (tcssDev->evaluateInteger("IOMA", &ioma) == kIOReturnSuccess) ioma64 = ioma;
		OSSafeReleaseNULL(r);
		if (tcssDev->evaluateInteger("PIDS", &pids) != kIOReturnSuccess) pids = 0;
		if (!ioma64 || !pids || (ioma64 & 0xFFF)) {
			snprintf(b, sizeof(b), "IOMA / PIDS (TcssSsdt) found, but unusable: IOMA 0x%llx PIDS 0x%x", (unsigned long long)ioma64, (unsigned)pids);
			setProperty("TBT IOM", b);
			return;
		}
		iomBase = ioma64 + pids;
		IOMemoryDescriptor *md = IOMemoryDescriptor::withPhysicalAddress((IOPhysicalAddress)iomBase, 0x1000, kIODirectionInOut);
		if (md) { iomMap = md->map(kIOMapInhibitCache); md->release(); }
		// Port status offset by CPU (Linux iom_acpi_ids): Tiger Lake 0x560,
		// Alder / Raptor / Meteor Lake 0x160; other CPUs: control register only.
		switch (cpuModel) {
		case 0x8C: case 0x8D: iomOff = 0x560; break;
		case 0x97: case 0x9A: case 0xB7: case 0xBA: case 0xBF: case 0xAA: case 0xAC: iomOff = 0x160; break;
		default: iomOff = 0; break;
		}
		iomStride = 4;
		if (iomOff) snprintf(iomHow, sizeof(iomHow), "TcssSsdt IOMA+PIDS (port status +0x%x)", iomOff);
		else snprintf(iomHow, sizeof(iomHow), "TcssSsdt IOMA+PIDS (no port status map)");
	}
	if (!iomMap) {
		snprintf(b, sizeof(b), "%s: can't map 0x%llx", iomHow, (unsigned long long)iomBase);
		setProperty("TBT IOM", b);
		return;
	}
	iomPublishAwake("awake at start");
}

void S0ixStandby::iomRead(uint32_t out[kMaxTbt])
{
	for (uint32_t p = 0; p < kMaxTbt; p++) out[p] = 0xFFFFFFFF;
	if (!iomMap || !iomOff) return;
	volatile uint8_t *base = (volatile uint8_t *)iomMap->getVirtualAddress();
	for (uint32_t p = 0; p < kMaxTbt; p++)
		out[p] = *(volatile uint32_t *)(base + iomOff + p * iomStride);
}

static uint32_t iomCtlRead(IOMemoryMap *m)
{
	if (!m) return 0xFFFFFFFF;
	return *(volatile uint32_t *)((volatile uint8_t *)m->getVirtualAddress() + 0x40);
}

static void iomCtlDecode(uint32_t v, char *o, size_t cap)
{
	if (v == 0xFFFFFFFF) { snprintf(o, cap, "IOM ctl ?"); return; }
	snprintf(o, cap, "TCSS D3cold req (TD3C) %u, TACK %u, DPOF %u", (v >> 15) & 1, (v >> 16) & 1, (v >> 17) & 1);
}

// Awake, from a timer: TD3C etc. (D3C._STA can't be read: macOS rejects dotted
// paths, and the power resource isn't a device of its own.)
void S0ixStandby::iomPublishAwake(const char *when)
{
	if (!iomMap) return;
	char c[80], b[320];
	iomCtlDecode(iomCtlRead(iomMap), c, sizeof(c));
	snprintf(b, sizeof(b), "%s at 0x%llx; %s: %s", iomHow, (unsigned long long)iomBase, when, c);
	setProperty("TBT IOM", b);
	LOG("TBT IOM %s", b);
}

static void iomDecode(uint32_t v, char *o, size_t cap)
{
	if (v == 0xFFFFFFFF) { snprintf(o, cap, "?"); return; }
	const char *act;
	char tmp[8];
	switch ((v >> 6) & 0xF) {
	case 0x0: act = "idle"; break;
	case 0x3: act = "USB"; break;
	case 0x4: act = "safe mode"; break;
	case 0x5: act = "DP"; break;
	case 0x6: act = "DP+USB"; break;
	case 0x7: act = "TBT"; break;
	case 0xC: act = "alt USB"; break;
	case 0xD: act = "alt TBT+USB"; break;
	default: snprintf(tmp, sizeof(tmp), "act %x", (v >> 6) & 0xF); act = tmp; break;
	}
	snprintf(o, cap, "%s%s%s%s%s (0x%08x)", (v >> 31) & 1 ? "connected " : "", act,
	         ((v >> 12) & 1) ? " HPD" : "", ((v >> 14) & 1) ? " HPD-TBT" : "", ((v >> 10) & 1) ? " UFP" : "", v);
}

// Deep Idle sleep action. Diag: snapshot. -s0ixtbtpm: the Linux sequence when
// nothing is connected and the firmware is held up.
void S0ixStandby::tbtSleep()
{
	tbtAtSleep.valid = tbtAfterSleep.valid = tbtAtWake.valid = tbtAfterWake.valid = false;
	for (uint32_t i = 0; i < kMaxTbt; i++) { tbtReleased[i] = false; tbtNote[i] = nullptr; tbtIomBefore[i] = tbtIomAfter[i] = 0xFFFFFFFF; }
	tbtKicked = false;
	tcssValid = false;
	if (lastSleepType != kSleepTypeDeepIdle) return;
	xhciSleepSnap();   // -s0ixtbtdiag, read only: before -s0ixtcssrtd3 can change its power
	// A driver can bind after the boot search: check again at every sleep.
	if (tcssRtd3) tcssSleep();   // checks a bound driver's D-state itself
	if (!tbtDiag && !tbtPm) return;
	if (!tbtNhiCount && !tbtRpCount && !iomMap) return;
	tbtSnap(tbtAtSleep);
	if (!tbtPm) return;
	for (uint32_t i = 0; i < tbtNhiCount; i++) {
		IOPCIDevice *d = tbtNhi[i].dev;
		if (d->getClient()) { tbtNote[i] = "a driver bound it after boot: left alone"; continue; }
		uint32_t c22 = d->configRead32(kVsCap22);
		if (tbtAtSleep.connected) { tbtNote[i] = "device connected: left alone"; continue; }
		if (c22 == 0xFFFFFFFF) { tbtNote[i] = "config unreadable"; continue; }
		bool kicked = false;
		if (!(c22 & kForcePower)) {
			uint32_t v[kMaxTbt];
			iomRead(v);
			if (!iomOff || !iomHpdStale(v)) { tbtNote[i] = "FORCE_POWER already off"; continue; }
			// Stale HPD from the dock's tunnel: start the firmware so its
			// connection manager sees nothing connected and drops it (Linux
			// does this at every resume: FORCE_POWER, wait for FW_READY).
			for (uint32_t p = 0; p < kMaxTbt; p++) tbtIomBefore[p] = v[p];
			c22 &= ~(0xFFu << 24);
			c22 |= (0x22u << 24) | kForcePower;
			d->configWrite32(kVsCap22, c22);
			bool ready = false;
			int readyMs = 0;
			for (int t = 0; t < 1000 && !ready; t++) {
				if (d->configRead32(kVsCap9) & kFwReady) { ready = true; readyMs = t; }
				else IODelay(1000);
			}
			bool cleared = false;
			for (int t = 0; t < 500 && ready && !cleared; t++) {
				iomRead(v);
				if (!iomHpdStale(v)) cleared = true;
				else IODelay(1000);
			}
			iomRead(v);
			for (uint32_t p = 0; p < kMaxTbt; p++) tbtIomAfter[p] = v[p];
			tbtKicked = true;
			static char kickNote[kMaxTbt][96];
			if (!ready) snprintf(kickNote[i], sizeof(kickNote[i]), "firmware restart: no FW_READY in 1 s, FORCE_POWER off again");
			else snprintf(kickNote[i], sizeof(kickNote[i]), "firmware restart: FW_READY after %d ms, stale HPD %s, then PREPARE_FOR_RESET",
			              readyMs, cleared ? "cleared" : "still set (expected)");
			tbtNote[i] = kickNote[i];
			kicked = true;
			if (!ready) {   // firmware didn't come up: just take FORCE_POWER back off
				d->configWrite32(kVsCap22, c22 & ~kForcePower);
				continue;
			}
		}
		// LC mailbox: PREPARE_FOR_RESET, wait for DONE (500 ms), clear VALID
		d->configWrite32(kVsCap19, ((kLcPrepareForReset << 1) & 0xFE) | kMbxValid);
		bool done = false;
		for (int t = 0; t < 500 && !done; t++) {
			if (d->configRead32(kVsCap18) & kMbxDone) done = true;
			else IODelay(1000);
		}
		d->configWrite32(kVsCap19, 0);
		if (!done) {
			tbtNote[i] = kicked ? "firmware restart: PREPARE_FOR_RESET not confirmed: left powered"
			                    : "mailbox PREPARE_FOR_RESET not confirmed in 500 ms: left powered";
			continue;
		}
		d->configWrite32(kVsCap22, c22 & ~kForcePower);
		if (kicked) continue;   // it was off before: stays off at wake (note set above)
		tbtReleased[i] = true;
		tbtNote[i] = "mailbox done, FORCE_POWER cleared";
	}
	tbtSnap(tbtAfterSleep);
}

// First thing at the wake action: FORCE_POWER back on where it was cleared
// (DMA delay 0x22 as Linux), so the firmware runs again for a dock plugged in
// later. FW_READY is checked at the publish timer, not waited for here.
void S0ixStandby::tbtWake()
{
	if (tcssRtd3) tcssWake();
	if ((!tbtDiag && !tbtPm) || !tbtAtSleep.valid) return;
	tbtSnap(tbtAtWake);
	for (uint32_t i = 0; i < tbtNhiCount; i++) {
		if (!tbtReleased[i]) continue;
		IOPCIDevice *d = tbtNhi[i].dev;
		uint32_t c22 = d->configRead32(kVsCap22);
		c22 &= ~(0xFFu << 24);
		c22 |= (0x22u << 24) | kForcePower;
		d->configWrite32(kVsCap22, c22);
	}
	tbtAfterWake.valid = false;
}

// Publish timer after a wake: FW_READY once more (up to ~1 s), then the report.
void S0ixStandby::tbtPublish()
{
	if (tcssRtd3) tcssPublish();
	if (xhciSleep[0]) xhciPublish(true);
	if (!tbtAtSleep.valid) return;
	bool any = false;
	for (uint32_t i = 0; i < tbtNhiCount; i++) any |= tbtReleased[i];
	if (any) {
		for (int t = 0; t < 350; t++) {
			bool ready = true;
			for (uint32_t i = 0; i < tbtNhiCount; i++)
				if (tbtReleased[i] && !(tbtNhi[i].dev->configRead32(kVsCap9) & kFwReady)) ready = false;
			if (ready) break;
			IOSleep(3);
		}
	}
	tbtSnap(tbtAfterWake);
	static char buf[1800];
	size_t n = 0;
	auto line = [&](const char *what, const TbtSnap &s) {
		if (!s.valid) return;
		snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, "%s%s: %s", n ? "; " : "", what,
		      s.connected ? "connected" : "nothing connected"));
		for (uint32_t i = 0; i < tbtNhiCount; i++)
			snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, ", NHI %02x.%x D%u FW_READY %u FORCE_POWER %u",
			      tbtNhi[i].slot >> 3, tbtNhi[i].slot & 7, s.pmcsr[i] == 0xFFFF ? 9u : (unsigned)(s.pmcsr[i] & 3),
			      (unsigned)((s.cap9[i] >> 31) & 1), (unsigned)((s.cap22[i] >> 1) & 1)));
		for (uint32_t i = 0; i < tbtRpCount; i++)
			snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, ", RP %02x.%x link %s", tbtRp[i].slot >> 3,
			      tbtRp[i].slot & 7, s.lnksta[i] == 0xFFFF ? "?" : ((s.lnksta[i] >> 13) & 1) ? "up" : "down"));
		if (iomMap) {
			char c[80];
			iomCtlDecode(s.iomCtl, c, sizeof(c));
			snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, ", %s", c));
		}
		if (iomMap && iomOff)
			for (uint32_t p = 0; p < kMaxTbt; p++) {
				char d[64];
				iomDecode(s.iom[p], d, sizeof(d));
				snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, ", IOM p%u %s", p, d));
			}
	};
	line("sleep", tbtAtSleep);
	if (tbtPm) line("after release", tbtAfterSleep);
	line("wake", tbtAtWake);
	line("after wake", tbtAfterWake);
	if (tbtPm)
		for (uint32_t i = 0; i < tbtNhiCount; i++)
			if (tbtNote[i])
				snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, "; NHI %02x.%x: %s", tbtNhi[i].slot >> 3,
				      tbtNhi[i].slot & 7, tbtNote[i]));
	if (tbtKicked)
		snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, "; IOM before 0x%08x 0x%08x, after 0x%08x 0x%08x",
		      tbtIomBefore[0], tbtIomBefore[1], tbtIomAfter[0], tbtIomAfter[1]));
	setProperty("TBT last sleep", buf);
	iomPublishAwake("awake after the last wake");
	LOG("TBT last sleep: %s", buf);
	tbtAtSleep.valid = false;
}

void S0ixStandby::releaseTbt()
{
	for (uint32_t i = 0; i < tbtNhiCount; i++) OSSafeReleaseNULL(tbtNhi[i].dev);
	for (uint32_t i = 0; i < tbtRpCount; i++) OSSafeReleaseNULL(tbtRp[i].dev);
	tbtNhiCount = tbtRpCount = 0;
	OSSafeReleaseNULL(iomMap);
	OSSafeReleaseNULL(tcssDev);
	OSSafeReleaseNULL(tcssPrDev);
	for (uint32_t g = 0; g < kTcssGroups; g++) OSSafeReleaseNULL(tcssDma[g]);
	for (uint32_t i = 0; i < tbtOwnedCount; i++) OSSafeReleaseNULL(tbtOwnedDev[i]);
	tbtOwnedCount = 0;
	releaseXhci();
	OSSafeReleaseNULL(tcssXhci);
	OSSafeReleaseNULL(tcssXhcAcpi);
}

// ---------------------------------------------------------------------------
// -s0ixtcssrtd3
// ---------------------------------------------------------------------------
// macOS evaluates only a plain name on the device that owns it (a dotted
// path such as TBT0._STA gives kIOReturnBadArgument). So what the power
// resources do is done the same way by name: TBTn._OFF = if ITIM (TBT IMR
// valid) and TDMn.SD3C == 0: TGnF on the PCI root; TBTn._ON = if ITIM: TGnN;
// TBTn._STA = TDMn.STAT (TcssSsdt).
static const char *const kTcssOffM[2] = {"TG0F", "TG1F"};
static const char *const kTcssOnM[2]  = {"TG0N", "TG1N"};
static const char *const kTcssDma[2]  = {"TDM0", "TDM1"};

static int8_t tcssNum(IOACPIPlatformDevice *d, const char *m, IOReturn *ret = nullptr)
{
	if (!d) { if (ret) *ret = kIOReturnNotFound; return -1; }
	OSObject *o = nullptr;
	IOReturn r = d->evaluateObject(m, &o);
	if (ret) *ret = r;
	int v = -1;
	if (r == kIOReturnSuccess)
		if (OSNumber *n = OSDynamicCast(OSNumber, o)) v = (int)(n->unsigned32BitValue() & 0x7F);
	OSSafeReleaseNULL(o);
	return (int8_t)v;
}

// ITIM lives in the root scope: tried as an absolute name. -1 = unreadable.
static int8_t tcssItim(IOACPIPlatformDevice *root)
{
	int8_t v = tcssNum(root, "\\ITIM");
	if (v < 0) v = tcssNum(root, "ITIM");
	return v;
}

// Setup timer: the PCI root with TG0F / TG0N (TcssSsdt) and its DMA devices
void S0ixStandby::tcssFind()
{
	const IORegistryPlane *plane = IORegistryEntry::getPlane("IOACPIPlane");
	IORegistryIterator *it = plane ? IORegistryIterator::iterateOver(plane, kIORegistryIterateRecursively) : nullptr;
	while (it && !tcssPrDev) {
		IORegistryEntry *e = it->getNextObject();
		if (!e) break;
		IOACPIPlatformDevice *d = OSDynamicCast(IOACPIPlatformDevice, e);
		if (d && ((d->validateObject(kTcssOffM[0]) == kIOReturnSuccess && d->validateObject(kTcssOnM[0]) == kIOReturnSuccess) ||
		          (d->validateObject(kTcssOffM[1]) == kIOReturnSuccess && d->validateObject(kTcssOnM[1]) == kIOReturnSuccess))) {
			d->retain();
			tcssPrDev = d;
		}
	}
	if (it) it->release();
	char b[480];
	if (!tcssPrDev) {
		tcssRtd3 = false;
		setProperty("TCSS RTD3", "-s0ixtcssrtd3 on, but no TG0F / TG0N (TcssSsdt Thunderbolt group methods) in ACPI: off");
		return;
	}
	if (!tbtRpCount) {
		tcssRtd3 = false;
		setProperty("TCSS RTD3", "-s0ixtcssrtd3 on, but no Thunderbolt root port (00:07.x) to tell whether something is connected: off");
		return;
	}
	// DMA devices: children of the PCI root in the ACPI plane, by name
	OSIterator *ci = tcssPrDev->getChildIterator(plane);
	while (ci) {
		IORegistryEntry *e = OSDynamicCast(IORegistryEntry, ci->getNextObject());
		if (!e) break;
		IOACPIPlatformDevice *d = OSDynamicCast(IOACPIPlatformDevice, e);
		if (!d) continue;
		for (uint32_t g = 0; g < kTcssGroups; g++)
			if (!tcssDma[g] && d->getName() && !strncmp(d->getName(), kTcssDma[g], 4)) { d->retain(); tcssDma[g] = d; }
		if (!tcssXhcAcpi && d->getName() && !strncmp(d->getName(), "TXHC", 4)) { d->retain(); tcssXhcAcpi = d; }
	}
	OSSafeReleaseNULL(ci);
	int8_t itim = tcssItim(tcssPrDev);
	size_t n = 0;
	snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "on (-s0ixtcssrtd3): %s, ITIM %d", tcssPrDev->getName(), itim));
	for (uint32_t g = 0; g < kTcssGroups; g++) {
		tcssHave[g] = tcssDma[g] && tcssPrDev->validateObject(kTcssOffM[g]) == kIOReturnSuccess &&
		              tcssPrDev->validateObject(kTcssOnM[g]) == kIOReturnSuccess;
		IOReturn r = kIOReturnSuccess;
		int8_t st = tcssDma[g] ? tcssNum(tcssDma[g], "STAT", &r) : -1;
		if (st < 0) tcssHave[g] = false;
		if (!tcssDma[g]) snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ", group %u: no %s", g, kTcssDma[g]));
		else if (st < 0) snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ", group %u: %s.STAT error 0x%x", g, kTcssDma[g], (unsigned)r));
		else snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ", group %u: %s.STAT %d SD3C %d", g, kTcssDma[g], st,
		                                  tcssNum(tcssDma[g], "SD3C")));
	}
	tcssHaveD3c = tcssXhci && tcssXhcAcpi && tcssPrDev->validateObject("TCOF") == kIOReturnSuccess &&
	              tcssPrDev->validateObject("TCON") == kIOReturnSuccess;
	if (tcssHaveD3c)
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ", D3C (TCOF / TCON) with TCSS xHCI 00:%02x.%x, TXHC.SD3C %d",
		      tcssXhci->getDeviceNumber(), tcssXhci->getFunctionNumber(), tcssNum(tcssXhcAcpi, "SD3C")));
	else
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ", no D3C (%s)",
		      !tcssXhci ? "no TCSS xHCI" : !tcssXhcAcpi ? "no TXHC in ACPI" : "no TCOF / TCON"));
	if (tbtOwner[0])
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "; controller driven (%s): only when that driver left it in D3hot", tbtOwner));
	if (itim == 0) {
		tcssRtd3 = false;
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "; ITIM 0 (TBT image not valid, as _ON/_OFF): off"));
	}
	setProperty("TCSS RTD3", b);
	LOG("TCSS RTD3 %s", b);
}

// Config space of a function that may lose power (D3cold): what Linux's
// pci_save_state keeps. Restored at wake only if it was actually lost.
static const UInt8 kCapMsi = 0x05, kCapMsix = 0x11;   // PCI capability IDs

void S0ixStandby::pcfgSave(IOPCIDevice *d, PcfgSave &s)
{
	s = PcfgSave {};
	if (!d) return;
	for (uint32_t i = 0; i < 16; i++) s.hdr[i] = d->configRead32((UInt8)(i * 4));
	if (s.hdr[0] == 0xFFFFFFFF) return;
	s.type = (uint8_t)((s.hdr[3] >> 16) & 0x7F);
	UInt8 o = 0;
	if (d->findPCICapability(kCapMsi, &o) && o) {
		s.msi = o;
		for (uint32_t i = 0; i < 6; i++) s.msiReg[i] = d->configRead32((UInt8)(o + i * 4));
	}
	o = 0;
	if (d->findPCICapability(kCapMsix, &o) && o) { s.msix = o; s.msixCtl = d->configRead16((UInt8)(o + 2)); }
	o = 0;
	if (d->findPCICapability(kIOPCIPCIExpressCapability, &o) && o) {
		s.pcie = o;
		s.devCtl = d->configRead16((UInt8)(o + 0x08));
		s.lnkCtl = d->configRead16((UInt8)(o + 0x10));
		s.devCtl2 = d->configRead16((UInt8)(o + 0x28));
	}
	s.valid = true;
}

bool S0ixStandby::pcfgRestore(IOPCIDevice *d, const PcfgSave &s)
{
	if (!d || !s.valid || d->configRead32(0) != s.hdr[0]) return false;   // not back (or a different function)
	const uint8_t key = s.type == 1 ? 0x18 : 0x10;                      // bus numbers / BAR0
	if (d->configRead32(key) == s.hdr[key / 4]) return false;           // kept its state
	if (s.pcie) {
		d->configWrite16((UInt8)(s.pcie + 0x08), s.devCtl);
		d->configWrite16((UInt8)(s.pcie + 0x28), s.devCtl2);
		d->configWrite16((UInt8)(s.pcie + 0x10), s.lnkCtl);
	}
	const uint32_t last = s.type == 1 ? 12 : 9;                         // type 1: windows up to 0x30
	for (uint32_t i = 4; i <= last; i++) d->configWrite32((UInt8)(i * 4), s.hdr[i]);
	d->configWrite32(0x0C, s.hdr[3] & 0x0000FFFF);                       // cache line, latency
	d->configWrite32(0x3C, s.hdr[15]);
	if (s.msi) {
		const uint16_t ctl = (uint16_t)(s.msiReg[0] >> 16);
		const uint32_t dw = ((ctl & (1u << 7)) ? 4u : 3u) + ((ctl & (1u << 8)) ? 1u : 0u);   // 64-bit, per-vector mask
		for (uint32_t i = 1; i < dw; i++) d->configWrite32((UInt8)(s.msi + i * 4), s.msiReg[i]);
		d->configWrite16((UInt8)(s.msi + 2), ctl);
	}
	if (s.msix) d->configWrite16((UInt8)(s.msix + 2), s.msixCtl);
	d->configWrite16(kIOPCIConfigCommand, (UInt16)(s.hdr[1] & 0xFFFF));   // last, as Linux
	return true;
}

static bool pciD3hot(IOPCIDevice *d)
{
	UInt8 pm = 0;
	if (!d || !d->findPCICapability(kIOPCIPowerManagementCapability, &pm) || !pm) return false;
	uint16_t v = d->configRead16((UInt8)(pm + 4));
	return v != 0xFFFF && (v & 3) == 3;
}

// Deep Idle sleep action, after the drivers have slept. Linux (ACPI power
// resources, _PR3 = D3C + TBTn on each Thunderbolt function, D3C on the
// TCSS xHCI): the groups off first, then D3C (TCOF: TCSS xHCI off, IOM TD3C).
void S0ixStandby::tcssSleep()
{
	for (uint32_t g = 0; g < kTcssGroups; g++) {
		tcssOff[g] = false;
		tcssStaBefore[g] = tcssStaAfterOff[g] = tcssStaAfterOn[g] = -1;
		tcssRetOff[g] = tcssRetOn[g] = kIOReturnSuccess;
	}
	tcssNote = nullptr;
	tcssD3cDid = false;
	tcssD3cWhy = 0;
	tcssRetD3cOff = tcssRetD3cOn = kIOReturnSuccess;
	tcssCtlAfterOff = tcssCtlAfterOn = tcssXhcIdAfterOff = tcssXhcIdAfterOn = 0xFFFFFFFF;
	tcssCfgCount = tcssCfgRestored = 0;
	if (!tcssPrDev) return;
	tcssValid = true;
	if (tbtConnected()) { tcssNote = "something connected: left alone"; return; }
	if (iomMap && iomOff) {
		uint32_t v[kMaxTbt];
		iomRead(v);
		for (uint32_t p = 0; p < kMaxTbt; p++)
			if (v[p] != 0xFFFFFFFF && (v[p] >> 31)) { tcssNote = "a Type-C port is connected: left alone"; return; }
	}
	// A driver that owns a Thunderbolt controller must have put it in D3hot:
	// it does its own handshake first (as Linux's driver before the PCI core
	// takes the function to D3cold).
	for (uint32_t i = 0; i < tbtOwnedCount; i++)
		if (!pciD3hot(tbtOwnedDev[i])) { tcssNote = "the controller's driver left it out of D3hot: left alone"; return; }
	for (uint32_t i = 0; i < tbtNhiCount; i++)
		if (tbtNhi[i].dev->getClient() && !pciD3hot(tbtNhi[i].dev)) {
			tcssNote = "a driver bound the controller after boot and left it out of D3hot: left alone";
			return;
		}
	// Save what loses power: the controllers, the root ports, the TCSS xHCI.
	auto keep = [&](IOPCIDevice *d) {
		if (!d || tcssCfgCount >= kTcssCfgMax) return;
		pcfgSave(d, tcssCfg[tcssCfgCount]);
		if (tcssCfg[tcssCfgCount].valid) tcssCfgDev[tcssCfgCount++] = d;
	};
	for (uint32_t i = 0; i < tbtOwnedCount; i++) keep(tbtOwnedDev[i]);
	for (uint32_t i = 0; i < tbtNhiCount; i++) keep(tbtNhi[i].dev);
	for (uint32_t i = 0; i < tbtRpCount; i++) keep(tbtRp[i].dev);
	if (tcssHaveD3c) keep(tcssXhci);
	bool groupsOff = true;
	for (uint32_t g = 0; g < kTcssGroups; g++) {
		if (!tcssHave[g]) continue;
		tcssStaBefore[g] = tcssNum(tcssDma[g], "STAT");
		if (tcssStaBefore[g] == 0) continue;                // already off
		if (tcssStaBefore[g] != 1) { groupsOff = false; continue; }   // unknown
		if (tcssNum(tcssDma[g], "SD3C") > 0) { tcssStaBefore[g] = 2; groupsOff = false; continue; }   // firmware asked to skip D3cold
		OSObject *r = nullptr;
		tcssRetOff[g] = tcssPrDev->evaluateObject(kTcssOffM[g], &r);
		OSSafeReleaseNULL(r);
		tcssStaAfterOff[g] = tcssNum(tcssDma[g], "STAT");
		tcssOff[g] = (tcssRetOff[g] == kIOReturnSuccess && tcssStaAfterOff[g] == 0);
		groupsOff &= tcssOff[g];
	}
	// D3C last, only with every group off and the TCSS xHCI in D3hot (its driver asleep).
	if (!tcssHaveD3c) tcssD3cWhy = 1;
	else if (!groupsOff) tcssD3cWhy = 2;
	else if (!pciD3hot(tcssXhci)) tcssD3cWhy = 3;
	else if (tcssNum(tcssXhcAcpi, "SD3C") > 0) tcssD3cWhy = 4;
	else {
		OSObject *r = nullptr;
		tcssRetD3cOff = tcssPrDev->evaluateObject("TCOF", &r);
		OSSafeReleaseNULL(r);
		tcssD3cDid = tcssRetD3cOff == kIOReturnSuccess;
		tcssCtlAfterOff = iomCtlRead(iomMap);
		tcssXhcIdAfterOff = tcssXhci->configRead32(0);
		tcssD3cWhy = 5;
	}
}

// First at the wake action, before any driver: the reverse order, D3C on
// (TCON), then the groups, then config space where it was lost.
void S0ixStandby::tcssWake()
{
	if (!tcssPrDev || !tcssValid) return;
	if (tcssD3cDid) {
		OSObject *r = nullptr;
		tcssRetD3cOn = tcssPrDev->evaluateObject("TCON", &r);
		OSSafeReleaseNULL(r);
		tcssCtlAfterOn = iomCtlRead(iomMap);
		tcssXhcIdAfterOn = tcssXhci ? tcssXhci->configRead32(0) : 0xFFFFFFFF;
	}
	for (uint32_t g = 0; g < kTcssGroups; g++) {
		if (!tcssOff[g]) continue;
		OSObject *r = nullptr;
		tcssRetOn[g] = tcssPrDev->evaluateObject(kTcssOnM[g], &r);
		OSSafeReleaseNULL(r);
		tcssStaAfterOn[g] = tcssNum(tcssDma[g], "STAT");
	}
	for (uint32_t i = 0; i < tcssCfgCount; i++)
		if (pcfgRestore(tcssCfgDev[i], tcssCfg[i])) tcssCfgRestored |= 1u << i;
}

void S0ixStandby::tcssPublish()
{
	if (!tcssValid) return;
	tcssValid = false;
	char b[640];
	size_t n = 0;
	if (tcssNote) snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "%s", tcssNote));
	for (uint32_t g = 0; g < kTcssGroups && !tcssNote; g++) {
		if (!tcssHave[g]) continue;
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "%sgroup %u: %s.STAT %d", n ? "; " : "", g, kTcssDma[g],
		      tcssStaBefore[g] == 2 ? 1 : tcssStaBefore[g]));
		if (tcssStaBefore[g] == 2) { snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, " (SD3C set: left alone)")); continue; }
		if (tcssStaBefore[g] == 0) { snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, " (already off)")); continue; }
		if (tcssStaBefore[g] != 1) { snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, " (left alone)")); continue; }
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ", %s 0x%x -> STAT %d", kTcssOffM[g], (unsigned)tcssRetOff[g], tcssStaAfterOff[g]));
		if (tcssOff[g])
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ", wake %s 0x%x -> STAT %d", kTcssOnM[g], (unsigned)tcssRetOn[g],
			      tcssStaAfterOn[g]));
	}
	if (!tcssNote) {
		static const char *const kWhy[] = {"", "no D3C", "a group stayed on", "TCSS xHCI not in D3hot",
		                                   "TXHC.SD3C set (firmware: skip D3cold)", ""};
		if (tcssD3cWhy == 5) {
			char c0[80], c1[80];
			iomCtlDecode(tcssCtlAfterOff, c0, sizeof(c0));
			iomCtlDecode(tcssCtlAfterOn, c1, sizeof(c1));
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "; D3C: TCOF 0x%x -> %s, TCSS xHCI id 0x%08x; wake TCON 0x%x -> %s, xHCI id 0x%08x",
			      (unsigned)tcssRetD3cOff, c0, tcssXhcIdAfterOff, (unsigned)tcssRetD3cOn, c1, tcssXhcIdAfterOn));
		} else if (tcssD3cWhy && tcssD3cWhy < 5)
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "; D3C left on (%s)", kWhy[tcssD3cWhy]));
		if (tcssCfgCount) {
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "; config restored:"));
			bool any = false;
			for (uint32_t i = 0; i < tcssCfgCount; i++)
				if (tcssCfgRestored & (1u << i)) {
					any = true;
					snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, " 00:%02x.%x", tcssCfgDev[i]->getDeviceNumber(),
					      tcssCfgDev[i]->getFunctionNumber()));
				}
			if (!any) snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, " none needed"));
		}
	}
	setProperty("TCSS RTD3 last sleep", b);
	LOG("TCSS RTD3 last sleep: %s", b);
}
