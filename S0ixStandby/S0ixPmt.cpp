// -s0ixpmtdump: Intel Platform Monitoring Technology (PMT) telemetry, read only.
//
// The hardware counters the PCU, the PMC and other units keep (what Intel
// SoC Watch reads; Linux: /sys/class/intel_pmt/telem*). Each telemetry
// region is read in full at the Deep Idle sleep action and again first at
// wake: the counters that move during the sleep, and how they differ between
// a sleep that reaches PC10 and one that stays at PC8, point at the unit that
// holds the package. Decoding the offsets needs Intel's per-GUID description
// (github.com/intel/Intel-PMT); the raw deltas already show which counters
// differ.
//
// Discovery as Linux drivers/platform/x86/intel/vsec.c + pmt/telemetry.c +
// pmt/class.c: an Intel function on bus 0 with a DVSEC or VSEC extended
// capability of ID 2 (telemetry), revision 1; its entries in BAR[tbir] at
// the table offset, one discovery header each (access type, GUID, base
// offset, size). Linux's per-device quirks (table offset in units of 8
// bytes, "early client" local addressing) are applied from Linux's own
// device table; any other device uses the plain layout.

#include "S0ixStandby.hpp"
#include <IOKit/IOLib.h>
#include <IOKit/pci/IOPCIDevice.h>

#define LOG(fmt, ...)  s0ixLog(fmt, ##__VA_ARGS__)

static const uint32_t kSleepTypeDeepIdle = 7;   // kIOPMSleepTypeDeepIdle

static inline void snAdd(size_t &n, size_t cap, int r)
{
	if (r <= 0 || cap == 0 || n >= cap) return;
	size_t add = (size_t)r;
	n = (add < cap - n) ? (n + add) : (cap - 1);
}

namespace {

enum : uint8_t { kQuirkTableShift = 1, kQuirkEarlyHw = 2 };

struct PmtQuirk { uint16_t did; uint8_t quirks; };

// Linux intel_vsec.c tgl_info (VSEC_QUIRK_TABLE_SHIFT | VSEC_QUIRK_EARLY_HW):
// TGL, ADL and RPL client telemetry. MTL / LNL: no quirks.
const PmtQuirk kPmtQuirks[] = {
	{ 0x9a0d, kQuirkTableShift | kQuirkEarlyHw },   // Tiger Lake
	{ 0x467d, kQuirkTableShift | kQuirkEarlyHw },   // Alder Lake
	{ 0xa77d, kQuirkTableShift | kQuirkEarlyHw },   // Raptor Lake
};

const uint16_t kExtCapVsec = 0x0B, kExtCapDvsec = 0x23, kVsecTelemetry = 2;
const uint8_t kAccessBarId = 2, kAccessLocal = 3;

uint8_t pmtQuirks(uint16_t did)
{
	for (const PmtQuirk &q : kPmtQuirks)
		if (q.did == did) return q.quirks;
	return 0;
}

inline uint32_t mmio32(IOMemoryMap *m, uint64_t off)
{
	return *reinterpret_cast<volatile uint32_t *>(m->getVirtualAddress() + off);
}

}   // namespace

// A BAR of the telemetry function, mapped once (several regions can share it).
IOMemoryMap *S0ixStandby::pmtBar(IOPCIDevice *dev, uint8_t bir)
{
	if (bir > 5) return nullptr;
	for (uint32_t i = 0; i < pmtBarCount; i++)
		if (pmtBars[i].dev == dev && pmtBars[i].bir == bir) return pmtBars[i].map;
	if (pmtBarCount >= kPmtMaxBars) return nullptr;
	IOMemoryMap *m = dev->mapDeviceMemoryWithRegister((UInt8)(kIOPCIConfigBaseAddress0 + 4 * bir));
	if (!m) return nullptr;
	pmtBars[pmtBarCount++] = { dev, bir, m };
	return m;
}

void S0ixStandby::pmtAddEntries(IOPCIDevice *dev, uint16_t did, uint8_t quirks, uint8_t entries, uint8_t entrySize,
                                uint32_t table)
{
	const uint8_t tbir = (uint8_t)(table & 7);
	uint64_t toff = table & ~7u;
	if (quirks & kQuirkTableShift) toff >>= 3;
	IOMemoryMap *disc = pmtBar(dev, tbir);
	if (!disc || !entrySize) return;
	for (uint32_t i = 0; i < entries && pmtCount < kPmtMax; i++) {
		const uint64_t d = toff + (uint64_t)i * entrySize * 4;
		if (d + 12 > disc->getLength()) break;
		const uint32_t h0 = mmio32(disc, d), guid = mmio32(disc, d + 4), base = mmio32(disc, d + 8);
		const uint8_t access = (uint8_t)(h0 & 0xF);
		const uint32_t size = ((h0 >> 12) & 0xFFFF) * 4;              // dwords -> bytes
		if (h0 == 0xFFFFFFFF || !size || access == 0xF) continue;     // reserved entry
		IOMemoryMap *m = nullptr;
		uint64_t off = 0;
		if (access == kAccessLocal) {
			if (base & 7) continue;                                    // BAR index must be 0
			m = disc;
			off = (quirks & kQuirkEarlyHw) ? base : d + (uint64_t)entrySize * 4 + base;
		} else if (access == kAccessBarId) {
			m = pmtBar(dev, (uint8_t)(base & 7));
			off = base & ~7u;
		} else {
			continue;                                                  // access type Linux doesn't read either
		}
		if (!m || off + size > m->getLength()) continue;
		PmtRegion &r = pmt[pmtCount];
		r.dev = dev;
		r.did = did;
		r.map = m;
		r.off = off;
		r.guid = guid;
		r.size = size;
		r.bytes = size > kPmtMaxBytes ? kPmtMaxBytes : size;
		r.atSleep = static_cast<uint32_t *>(IOMalloc(r.bytes));
		r.atWake = static_cast<uint32_t *>(IOMalloc(r.bytes));
		if (r.atSleep) bzero(r.atSleep, r.bytes);
		if (r.atWake) bzero(r.atWake, r.bytes);
		if (!r.atSleep || !r.atWake) {
			if (r.atSleep) IOFree(r.atSleep, r.bytes);
			if (r.atWake) IOFree(r.atWake, r.bytes);
			r = PmtRegion {};
			continue;
		}
		pmtCount++;
	}
}

void S0ixStandby::setupPmt()
{
	if (!pmtDump || pmtSearched) return;
	pmtSearched = true;
	OSDictionary *match = serviceMatching("IOPCIDevice");
	OSIterator *it = match ? getMatchingServices(match) : nullptr;
	OSSafeReleaseNULL(match);
	if (it) {
		while (OSObject *o = it->getNextObject()) {
			IOPCIDevice *dev = OSDynamicCast(IOPCIDevice, o);
			if (!dev || dev->getBusNumber() != 0) continue;
			const uint32_t id = dev->configRead32(kIOPCIConfigVendorID);
			if ((id & 0xFFFF) != 0x8086) continue;
			const uint16_t did = (uint16_t)(id >> 16);
			const uint8_t quirks = pmtQuirks(did);
			const uint32_t before = pmtCount;
			// DVSEC first, then VSEC, as Linux's probe. The extended capability
			// list is walked directly from 0x100 (IOPCIFamily's finder wants
			// extended IDs as negative values; walking needs no such detail).
			for (int pass = 0; pass < 2 && pmtCount == before; pass++) {
				const uint16_t want = pass == 0 ? kExtCapDvsec : kExtCapVsec;
				uint32_t pos = 0x100;
				for (int guard = 0; guard < 64 && pos >= 0x100 && pos <= 0xFFC; guard++) {
					const uint32_t ext = dev->extendedConfigRead32(pos);
					if (ext == 0 || ext == 0xFFFFFFFF) break;
					const uint32_t next = ext >> 20;
					if ((ext & 0xFFFF) == want) {
						const uint32_t h1 = dev->extendedConfigRead32(pos + 4);
						uint16_t vid, capId;
						uint8_t rev;
						if (pass == 0) {   // DVSEC: header 1 = vendor / rev / length, header 2 = ID
							vid = (uint16_t)(h1 & 0xFFFF);
							rev = (uint8_t)((h1 >> 16) & 0xF);
							capId = (uint16_t)(dev->extendedConfigRead32(pos + 8) & 0xFFFF);
						} else {           // VSEC: ID / rev / length in one header
							vid = 0x8086;
							capId = (uint16_t)(h1 & 0xFFFF);
							rev = (uint8_t)((h1 >> 16) & 0xF);
						}
						const uint32_t w = dev->extendedConfigRead32(pos + 8);
						const uint8_t entries = (uint8_t)((w >> 16) & 0xFF), entrySize = (uint8_t)(w >> 24);
						const uint32_t table = dev->extendedConfigRead32(pos + 0xC);
						if (pmtSeenLen < sizeof(pmtSeen) - 1)
							pmtSeenLen += (uint32_t)snprintf(pmtSeen + pmtSeenLen, sizeof(pmtSeen) - pmtSeenLen,
							    "%s00:%02x.%x %04x %s@0x%x id %u rev %u entries %u size %u table 0x%08x",
							    pmtSeenLen ? "; " : "", dev->getDeviceNumber(), dev->getFunctionNumber(), did,
							    pass == 0 ? "DVSEC" : "VSEC", pos, capId, rev, entries, entrySize, table);
						if (pmtSeenLen >= sizeof(pmtSeen)) pmtSeenLen = sizeof(pmtSeen) - 1;
						if (vid == 0x8086 && rev == 1 && capId == kVsecTelemetry)
							pmtAddEntries(dev, did, quirks, entries, entrySize, table);
					}
					if (next <= pos) break;
					pos = next;
				}
			}
			if (pmtCount > before) dev->retain();
		}
		it->release();
	}
	char b[900];
	size_t n = 0;
	if (!pmtCount) {
		snprintf(b, sizeof(b), "on (-s0ixpmtdump), but no Intel telemetry (PMT) region on bus 0%s%s",
		         pmtSeen[0] ? "; seen: " : " (no DVSEC / VSEC on any Intel bus-0 function)", pmtSeen);
	} else {
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "on (-s0ixpmtdump): %u region(s)", pmtCount));
		for (uint32_t i = 0; i < pmtCount; i++)
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "%s 00:%02x.%x %04x GUID 0x%08x %u bytes%s", i ? "," : ":",
			      pmt[i].dev->getDeviceNumber(), pmt[i].dev->getFunctionNumber(), pmt[i].did, pmt[i].guid, pmt[i].size,
			      pmt[i].bytes < pmt[i].size ? " (first part read)" : ""));
	}
	setProperty("PMT telemetry", b);
	LOG("PMT %s", b);
}

// Memory decode on for the reads (an unbound function may have it off).
void S0ixStandby::pmtRead(bool atWake)
{
	IOPCIDevice *last = nullptr;
	uint16_t cmd = 0;
	for (uint32_t i = 0; i < pmtCount; i++) {
		PmtRegion &r = pmt[i];
		if (r.dev != last) {
			if (last && !(cmd & kIOPCICommandMemorySpace)) last->configWrite16(kIOPCIConfigCommand, cmd);
			last = r.dev;
			cmd = r.dev->configRead16(kIOPCIConfigCommand);
			if (!(cmd & kIOPCICommandMemorySpace))
				r.dev->configWrite16(kIOPCIConfigCommand, (UInt16)(cmd | kIOPCICommandMemorySpace));
		}
		uint32_t *dst = atWake ? r.atWake : r.atSleep;
		for (uint32_t k = 0; k < r.bytes / 4; k++) dst[k] = mmio32(r.map, r.off + k * 4);
	}
	if (last && !(cmd & kIOPCICommandMemorySpace)) last->configWrite16(kIOPCIConfigCommand, cmd);
}

// Last at the Deep Idle sleep action, first at wake (Deep Idle only).
void S0ixStandby::pmtSleep()
{
	pmtValid = false;
	if (!pmtCount || lastSleepType != kSleepTypeDeepIdle) return;
	pmtRead(false);
	pmtSleptAt = true;
}

void S0ixStandby::pmtWake()
{
	if (!pmtSleptAt) return;
	pmtSleptAt = false;
	pmtRead(true);
	pmtValid = true;
}

void S0ixStandby::pmtPublish()
{
	if (!pmtValid) return;
	pmtValid = false;
	OSArray *regions = OSArray::withCapacity(pmtCount);
	if (!regions) return;
	char b[400];
	size_t n = 0;
	for (uint32_t i = 0; i < pmtCount; i++) {
		const PmtRegion &r = pmt[i];
		// 64-bit counters: a qword changed if either half did.
		uint32_t changed = 0;
		for (uint32_t k = 0; k + 1 < r.bytes / 4; k += 2)
			if (r.atSleep[k] != r.atWake[k] || r.atSleep[k + 1] != r.atWake[k + 1]) changed++;
		OSDictionary *d = OSDictionary::withCapacity(6);
		OSNumber *guid = OSNumber::withNumber(r.guid, 32), *size = OSNumber::withNumber(r.size, 32);
		OSNumber *slot = OSNumber::withNumber((uint32_t)((r.dev->getDeviceNumber() << 3) | r.dev->getFunctionNumber()), 32);
		OSData *s = OSData::withBytes(r.atSleep, r.bytes), *w = OSData::withBytes(r.atWake, r.bytes);
		if (d && guid && size && slot && s && w) {
			d->setObject("GUID", guid);
			d->setObject("Size", size);
			d->setObject("Function", slot);
			d->setObject("At sleep", s);
			d->setObject("At wake", w);
			regions->setObject(d);
		}
		OSSafeReleaseNULL(guid);
		OSSafeReleaseNULL(size);
		OSSafeReleaseNULL(slot);
		OSSafeReleaseNULL(s);
		OSSafeReleaseNULL(w);
		OSSafeReleaseNULL(d);
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "%sGUID 0x%08x: %u of %u counters moved during the sleep",
		      i ? "; " : "", r.guid, changed, r.bytes / 8));
	}
	setProperty("PMT last sleep data", regions);
	regions->release();
	setProperty("PMT last sleep", b);
	LOG("PMT last sleep: %s", b);
}

void S0ixStandby::releasePmt()
{
	IOPCIDevice *last = nullptr;
	for (uint32_t i = 0; i < pmtCount; i++) {
		PmtRegion &r = pmt[i];
		if (r.atSleep) IOFree(r.atSleep, r.bytes);
		if (r.atWake) IOFree(r.atWake, r.bytes);
		if (r.dev != last) { last = r.dev; r.dev->release(); }
		r = PmtRegion {};
	}
	pmtCount = 0;
	for (uint32_t i = 0; i < pmtBarCount; i++) OSSafeReleaseNULL(pmtBars[i].map);
	pmtBarCount = 0;
}
