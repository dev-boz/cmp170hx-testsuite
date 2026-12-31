#!/usr/bin/env python3
"""Read-only GA100 / CMP 170HX BAR0 fuse & capability probe (ZERO writes).

  sudo probe_cmp.py [--bdf 0000:43:00.0]

Register meanings and the memory / SM "potential" classes are community research, not NVIDIA
documentation: what a fuse burn would really add is unproven. Informational, not a health test.
"""
import argparse, glob, mmap, os, struct, subprocess, sys

PAIRS = [
    ("P0{0,3}",  (0, 3),  0x009),
    ("P1{1,4}",  (1, 4),  0x012),
    ("P2{2,5}",  (2, 5),  0x024),
    ("P3{6,11}", (6, 11), 0x840),
    ("P4{7,8}",  (7, 8),  0x180),
    ("P5{9,10}", (9, 10), 0x600),
]

TPC_DEF_ADDRS = [
    0x8205C8, 0x820508, 0x82050C, 0x820514,
    0x820564, 0x8205AC, 0x820B84, 0x820B80,
]

REGS = {
    "BOOT_0": 0x000000, "ACTIVE_LTCS": 0x100800, "MMU_LMR": 0x100CE0,
    "GFW_BOOT": 0x118234, "FUSECTRL": 0x820000, "IFF_RECORD": 0x820050,
    "CRC_STATUS": 0x820070, "EN_PROGRAM": 0x820078, "DIS_PROGRAM": 0x82007C,
    "DSOV": 0x820084, "SS_DP": 0x820224, "ECC_EN": 0x820228,
    "DIS_GEN3": 0x820250, "ECID_VENDOR": 0x82025C, "ECID_FAB": 0x820260,
    "ECID_LOT0": 0x820264, "ECID_LOT1": 0x820268, "ECID_WAFER": 0x82026C,
    "ECID_X": 0x820270, "ECID_Y": 0x820274, "ROP_L2_DIS": 0x8202C4,
    "GPC_DIS": 0x820350, "FBP_DIS": 0x820364, "FBPA_DIS": 0x820368,
    "FBIO_DIS": 0x82036C, "NVDEC_DIS": 0x820378, "PCIE_LANE_DIS": 0x820394,
    "SYS_PIPE_DIS": 0x8203A4, "SYS_PIPE_DEF": 0x8203AC, "DEVIDA": 0x8204D8,
    "MAGIC_D": 0x820520, "DEVIDB": 0x82056C, "BOOT_GEN23_DIS": 0x82057C,
    "BOOT_GEN3_DIS": 0x820580, "GPC_DEF": 0x8205C4, "FBP_DEF": 0x8205CC,
    "FBPA_DEF": 0x8205D0, "FBIO_DEF": 0x8205D4, "PCIE_LANE_DEF": 0x8205E4,
    "ROP_L2_DEF": 0x8205E8, "NVLINK_DIS": 0x820684, "NVLINK_DEF": 0x82068C,
    "PES_DIS": 0x820690, "PES_DEF": 0x820698, "ST_FBIO": 0x820C14,
    "ST_FBPA": 0x820C18, "ST_GPC": 0x820C1C, "ST_FBP": 0x820D38,
    "SKU_ID": 0x821060, "FBPA_NUM_ACTIVE": 0x9A0164, "FBPA_CFG1": 0x9A0204,
}

def bits(v, n=32):
    return [i for i in range(n) if (v >> i) & 1]

def pop(v):
    return bin(v).count("1")

def rd32(mm, off):
    if off + 4 > len(mm):
        return 0xDEAD0000
    return struct.unpack_from("<I", mm, off)[0]

def get_nvsmi():
    out = {}
    try:
        r = subprocess.check_output([
            "nvidia-smi",
            "--query-gpu=index,pci.bus_id,name,serial,uuid,vbios_version,memory.total,pcie.link.gen.current,pcie.link.width.current,temperature.gpu,ecc.mode.current",
            "--format=csv,noheader"
        ], stderr=subprocess.DEVNULL, text=True)
        for line in r.strip().splitlines():
            parts = [p.strip() for p in line.split(",")]
            if len(parts) >= 2:
                bdf = parts[1].lower()
                if bdf.startswith("00000000:"):
                    bdf = bdf[4:]
                out[bdf] = parts
    except Exception:
        pass
    return out

def classify_mem(devid, fbp_st, fbp_def, fbpa_def, fbio_def, rop_def):
    is_10g = devid in (0x2082, 0x20B0, 0x20F1)
    gib_per_fbp = 4 if is_10g else 8
    cur_fbp = 12 - pop(fbp_st & 0xFFF)
    good_fbp = 12 - pop(fbp_def & 0xFFF)
    recov = (fbp_st & ~fbp_def) & 0xFFF
    cur_gb = cur_fbp * gib_per_fbp
    std_gb = good_fbp * gib_per_fbp

    exp24 = sum(3 << (2 * k) for k in bits(fbp_def, 12))
    mismatch = []
    if (fbpa_def & 0xFFFFFF) != exp24: mismatch.append(f"FBPA!=exp(0x{exp24:06x})")
    if (fbio_def & 0xFFFFFF) != exp24: mismatch.append(f"FBIO!=exp(0x{exp24:06x})")
    if (rop_def  & 0xFFFFFF) != exp24: mismatch.append(f"ROP_L2!=exp(0x{exp24:06x})")
    mm_note = (" [WARN: " + ", ".join(mismatch) + "]") if mismatch else ""

    if is_10g:
        cat = f"10GB-SKU (cur {cur_gb}GB -> std {std_gb}GB; 4GiB/FBP){mm_note}"
    else:
        if (fbp_def & 0xFFF) == 0 and not mismatch:
            cat = "96GB (0 defective FBPs!)"
        elif good_fbp == 10:
            extra = " [6,11 LIVE -> 6-stack pkg!]" if not ((fbp_def >> 6) & 1) and not ((fbp_def >> 11) & 1) else ""
            cat = f"80GB (10/12 healthy FBPs){extra}{mm_note}"
        elif good_fbp == 8:
            if (fbp_def & 0xFFF) == 0x852:
                cat = f"64GB w/ 80GB potential (0x852: {{6,11}} dummy + {{1,4}} def -> SW-IFF test {{1,4}}){mm_note}"
            elif (fbp_def & 0xFFF) == 0x02D:
                cat = f"64GB (0x02D: {{0,2,3,5}} def; often 2 dummies -> low 80GB chance, SW-IFF needed){mm_note}"
            else:
                cat = f"64GB w/ 80GB potential? (def=0x{fbp_def&0xFFF:03x} -> SW-IFF test pairs){mm_note}"
        else:
            cat = f"OTHER ({good_fbp}/12 FBP = {std_gb}GB){mm_note}"
    return cur_gb, std_gb, recov, cat

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bdf", help="only this card, e.g. 0000:43:00.0")
    args = ap.parse_args()
    if os.geteuid() != 0:
        sys.exit("reading the card's registers needs root: run with sudo")
    nvsmi = get_nvsmi()
    devs = sorted(glob.glob(os.environ.get("CMP_SYSFS", "/sys/bus/pci/devices") + "/*"))
    if args.bdf:
        devs = [d for d in devs if os.path.basename(d).lower() == args.bdf.lower()]
    summary = []
    for d in devs:
        try:
            ven = open(os.path.join(d, "vendor")).read().strip().lower()
            dev = open(os.path.join(d, "device")).read().strip().lower()
        except OSError:
            continue
        if ven != "0x10de":
            continue
        bdf = os.path.basename(d).lower()
        res0 = os.path.join(d, "resource0")
        if not os.path.exists(res0):
            print(f"== {bdf} ({ven}:{dev}) NO resource0 ==")
            continue
        try:
            sz = os.path.getsize(res0)
            fd = os.open(res0, os.O_RDONLY)
            mm = mmap.mmap(fd, min(sz, 0x1000000), mmap.MAP_SHARED, mmap.PROT_READ)
        except Exception as e:
            print(f"== {bdf} ({ven}:{dev}) MAP ERR: {e} ==")
            continue

        boot0 = rd32(mm, 0)
        if boot0 in (0, 0xFFFFFFFF) or (boot0 & 0xFFFF0000) == 0xBADF0000:
            print(f"== {bdf} ({ven}:{dev}) BAR0 UNREADABLE BOOT0=0x{boot0:08x} ==")
            mm.close(); os.close(fd)
            continue

        arch = (boot0 >> 20) & 0x1FF
        if arch != 0x170:
            print(f"== {bdf} ({ven}:{dev}) Non-GA100 BOOT0=0x{boot0:08x} ==")
            mm.close(); os.close(fd)
            continue

        v = {k: rd32(mm, off) for k, off in REGS.items()}
        tpc_dis = [rd32(mm, 0x820760 + 4 * i) & 0xFF for i in range(8)]
        tpc_st  = [rd32(mm, 0x820C38 + 4 * i) & 0xFF for i in range(8)]
        tpc_def = [rd32(mm, TPC_DEF_ADDRS[i]) & 0xFF for i in range(8)]
        mm.close(); os.close(fd)

        gpc_dis = v["GPC_DIS"] & 0xFF
        gpc_st  = v["ST_GPC"] & 0xFF
        gpc_def = v["GPC_DEF"] & 0xFF
        pes_def = v["PES_DEF"] & 0xFFFFFF

        cur_tpcs = sum(8 - pop(tpc_st[i]) for i in range(8) if not ((gpc_st >> i) & 1))
        pot_tpcs = sum(8 - pop(tpc_def[i]) for i in range(8) if not ((gpc_def >> i) & 1))
        cur_sms, pot_sms = cur_tpcs * 2, pot_tpcs * 2

        fbp_dis = v["FBP_DIS"] & 0xFFF
        fbp_st  = v["ST_FBP"] & 0xFFF
        fbp_def = v["FBP_DEF"] & 0xFFF
        fbpa_def = v["FBPA_DEF"] & 0xFFFFFF
        fbio_def = v["FBIO_DEF"] & 0xFFFFFF
        rop_def  = v["ROP_L2_DEF"] & 0xFFFFFF
        devida = v["DEVIDA"] & 0xFFFF
        devidb = v["DEVIDB"] & 0xFFFF
        cur_gb, std_gb, recov, cat = classify_mem(int(dev, 16), fbp_st, fbp_def, fbpa_def, fbio_def, rop_def)

        lot = ((v["ECID_LOT1"] & 0xFFFFFFFF) << 32) | (v["ECID_LOT0"] & 0xFFFFFFFF)
        ecid = f"L{lot:X}-W{v['ECID_WAFER']}-X{v['ECID_X']}-Y{v['ECID_Y']}"
        smi = nvsmi.get(bdf)
        smi_s = f"idx={smi[0]} sn={smi[3]} vbios={smi[5]} mem={smi[6]} pcie=G{smi[7]}x{smi[8]} T={smi[9]}C ecc={smi[10]}" if smi else "no-nvsmi"

        print(f"================ {bdf} pci={dev} devidA/B=0x{devida:04x}/0x{devidb:04x} sku=0x{v['SKU_ID']:x} ================")
        print(f"  NVSMI : {smi_s}")
        print(f"  ECID  : {ecid} | BOOT0=0x{boot0:08x} GFW=0x{v['GFW_BOOT']:x} CRC=0x{v['CRC_STATUS']:x} DSOV={v['DSOV']&1} IFF=0x{v['IFF_RECORD']:08x}")
        print(f"  MEM   : {cat}")
        print(f"          FBP_DIS=0x{fbp_dis:03x} {bits(fbp_dis,12)} | ST_FBP=0x{fbp_st:03x} | FBP_DEF=0x{fbp_def:03x} {bits(fbp_def,12)} | RECOV=0x{recov:03x} {bits(recov,12)}")
        print(f"          FBPA_DEF=0x{fbpa_def:06x} FBIO_DEF=0x{fbio_def:06x} ROP_L2_DEF=0x{rop_def:06x} | ACTIVE_FBP={v['FBPA_NUM_ACTIVE']} LTCS={v['ACTIVE_LTCS']} LMR=0x{v['MMU_LMR']:x} CFG1=0x{v['FBPA_CFG1']:08x}")
        pinfo = []
        for pname, (a, b), _ in PAIRS:
            da = (fbp_def >> a) & 1; db = (fbp_def >> b) & 1
            sa = (fbp_st >> a) & 1; sb = (fbp_st >> b) & 1
            if da or db:
                st = "DEF" if (da and db) else f"PART-DEF({a if da else b})"
            elif sa or sb:
                st = "DIS-OK" if (sa and sb) else f"PART-DIS({a if sa else b})"
            else:
                st = "LIVE"
            pinfo.append(f"{pname}:{st}")
        print("          PAIRS: " + " | ".join(pinfo))
        print(f"  SM    : live={cur_sms} ({cur_tpcs} TPC) -> POTENTIAL={pot_sms} SM ({pot_tpcs} TPC)")
        print(f"          GPC_DIS=0x{gpc_dis:02x} {bits(gpc_dis,8)} | ST_GPC=0x{gpc_st:02x} | GPC_DEF=0x{gpc_def:02x} {bits(gpc_def,8)} | PES_DEF=0x{pes_def:06x}")
        print("          TPC_DEF: " + " ".join(f"G{i}:0x{tpc_def[i]:02x}" for i in range(8)))
        print("          TPC_ST : " + " ".join(f"G{i}:0x{tpc_st[i]:02x}" for i in range(8)))
        tpc_detail = []
        for i in range(8):
            gd = (gpc_def >> i) & 1
            pd = (pes_def >> (3 * i)) & 7
            td = tpc_def[i]
            if gd or td or pd:
                tpc_detail.append(f"G{i}(gdef={gd},tdef=0x{td:02x}{bits(td,8)},pesdef={pd})")
        print("          DEFECTS: " + (", ".join(tpc_detail) if tpc_detail else "NONE (perfect 128 SM die!)"))
        print(f"  OTHER : PCIE_LANE_DEF=0x{v['PCIE_LANE_DEF']:x} DIS=0x{v['PCIE_LANE_DIS']:x} | NVLINK_DEF=0x{v['NVLINK_DEF']:x} DIS=0x{v['NVLINK_DIS']:x} | SYS_PIPE_DEF=0x{v['SYS_PIPE_DEF']:x}")
        print(f"          GEN3_DIS={v['DIS_GEN3']} BOOT23={v['BOOT_GEN23_DIS']} BOOT3={v['BOOT_GEN3_DIS']} MAGIC_D=0x{v['MAGIC_D']:08x} | ECC_EN={v['ECC_EN']} SS_DP={v['SS_DP']}")
        summary.append((bdf, dev, smi[3] if smi else ecid, cur_gb, std_gb, f"0x{fbp_def:03x}", cur_sms, pot_sms, cat))

    print("\n================ SUMMARY TABLE ================")
    print(f"{'BDF':<13} {'PCI':<7} {'SERIAL/ECID':<18} {'FBP_DEF':<8} {'CUR->POT SM':<12} {'MEMORY CLASS'}")
    for bdf, dev, sid, cur_gb, std_gb, fdef, cs, ps, cat in summary:
        print(f"{bdf:<13} {dev:<7} {sid:<18} {fdef:<8} {cs:>3}->{ps:<3} SM   {cat}")

if __name__ == "__main__":
    main()
