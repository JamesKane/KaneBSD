// SPDX-License-Identifier: BSD-2-Clause
// Written by `./kb abi` from FreeBSD's sources. Do not edit.
//
// Numbers repeat between devices, so each header has a namespace of its own.

/// sys/fs/devfs/devfs.h
public enum DEVFS {
    public static var DEVFSIO_RADD: Ioctl { Ioctl(rawValue: 0xc0ec4400) }
    public static var DEVFSIO_RDEL: Ioctl { Ioctl(rawValue: 0x80044401) }
    public static var DEVFSIO_RAPPLY: Ioctl { Ioctl(rawValue: 0x80ec4402) }
    public static var DEVFSIO_RAPPLYID: Ioctl { Ioctl(rawValue: 0x80044403) }
    public static var DEVFSIO_RGETNEXT: Ioctl { Ioctl(rawValue: 0xc0ec4404) }
    public static var DEVFSIO_SUSE: Ioctl { Ioctl(rawValue: 0x8002440a) }
    public static var DEVFSIO_SAPPLY: Ioctl { Ioctl(rawValue: 0x8002440b) }
    public static var DEVFSIO_SGETNEXT: Ioctl { Ioctl(rawValue: 0xc002440c) }
}

/// sys/geom/geom_ctl.h
public enum GEOM_CTL {
    public static var GEOM_CTL: Ioctl { Ioctl(rawValue: 0x80404702) }
}

/// sys/net/bpf.h
public enum BPF {
    public static var BIOCGBLEN: Ioctl { Ioctl(rawValue: 0x40044266) }
    public static var BIOCSBLEN: Ioctl { Ioctl(rawValue: 0xc0044266) }
    public static var BIOCSETF: Ioctl { Ioctl(rawValue: 0x80104267) }
    public static var BIOCFLUSH: Ioctl { Ioctl(rawValue: 0x20004268) }
    public static var BIOCPROMISC: Ioctl { Ioctl(rawValue: 0x20004269) }
    public static var BIOCGDLT: Ioctl { Ioctl(rawValue: 0x4004426a) }
    public static var BIOCGETIF: Ioctl { Ioctl(rawValue: 0x4020426b) }
    public static var BIOCSETIF: Ioctl { Ioctl(rawValue: 0x8020426c) }
    public static var BIOCSRTIMEOUT: Ioctl { Ioctl(rawValue: 0x8010426d) }
    public static var BIOCGRTIMEOUT: Ioctl { Ioctl(rawValue: 0x4010426e) }
    public static var BIOCGSTATS: Ioctl { Ioctl(rawValue: 0x4008426f) }
    public static var BIOCIMMEDIATE: Ioctl { Ioctl(rawValue: 0x80044270) }
    public static var BIOCVERSION: Ioctl { Ioctl(rawValue: 0x40044271) }
    public static var BIOCGRSIG: Ioctl { Ioctl(rawValue: 0x40044272) }
    public static var BIOCSRSIG: Ioctl { Ioctl(rawValue: 0x80044273) }
    public static var BIOCGHDRCMPLT: Ioctl { Ioctl(rawValue: 0x40044274) }
    public static var BIOCSHDRCMPLT: Ioctl { Ioctl(rawValue: 0x80044275) }
    public static var BIOCGDIRECTION: Ioctl { Ioctl(rawValue: 0x40044276) }
    public static var BIOCSDIRECTION: Ioctl { Ioctl(rawValue: 0x80044277) }
    public static var BIOCSDLT: Ioctl { Ioctl(rawValue: 0x80044278) }
    public static var BIOCGDLTLIST: Ioctl { Ioctl(rawValue: 0xc0104279) }
    public static var BIOCLOCK: Ioctl { Ioctl(rawValue: 0x2000427a) }
    public static var BIOCSETWF: Ioctl { Ioctl(rawValue: 0x8010427b) }
    public static var BIOCFEEDBACK: Ioctl { Ioctl(rawValue: 0x8004427c) }
    public static var BIOCGETBUFMODE: Ioctl { Ioctl(rawValue: 0x4004427d) }
    public static var BIOCSETBUFMODE: Ioctl { Ioctl(rawValue: 0x8004427e) }
    public static var BIOCGETZMAX: Ioctl { Ioctl(rawValue: 0x4008427f) }
    public static var BIOCROTZBUF: Ioctl { Ioctl(rawValue: 0x40184280) }
    public static var BIOCSETZBUF: Ioctl { Ioctl(rawValue: 0x80184281) }
    public static var BIOCSETFNR: Ioctl { Ioctl(rawValue: 0x80104282) }
    public static var BIOCGTSTAMP: Ioctl { Ioctl(rawValue: 0x40044283) }
    public static var BIOCSTSTAMP: Ioctl { Ioctl(rawValue: 0x80044284) }
    public static var BIOCSETVLANPCP: Ioctl { Ioctl(rawValue: 0x80044285) }
    public static var BIOCGETIFLIST: Ioctl { Ioctl(rawValue: 0xc0104286) }
}

/// sys/net/if_gif.h
public enum IF_GIF {
    public static var GIFGOPTS: Ioctl { Ioctl(rawValue: 0xc0206996) }
    public static var GIFSOPTS: Ioctl { Ioctl(rawValue: 0x80206997) }
}

/// sys/net/if_gre.h
public enum IF_GRE {
    public static var GRESADDRS: Ioctl { Ioctl(rawValue: 0x80206965) }
    public static var GRESADDRD: Ioctl { Ioctl(rawValue: 0x80206966) }
    public static var GREGADDRS: Ioctl { Ioctl(rawValue: 0xc0206967) }
    public static var GREGADDRD: Ioctl { Ioctl(rawValue: 0xc0206968) }
    public static var GRESPROTO: Ioctl { Ioctl(rawValue: 0x80206969) }
    public static var GREGPROTO: Ioctl { Ioctl(rawValue: 0xc020696a) }
    public static var GREGKEY: Ioctl { Ioctl(rawValue: 0xc020696b) }
    public static var GRESKEY: Ioctl { Ioctl(rawValue: 0x8020696c) }
    public static var GREGOPTS: Ioctl { Ioctl(rawValue: 0xc020696d) }
    public static var GRESOPTS: Ioctl { Ioctl(rawValue: 0x8020696e) }
    public static var GREGPORT: Ioctl { Ioctl(rawValue: 0xc020696f) }
    public static var GRESPORT: Ioctl { Ioctl(rawValue: 0x80206970) }
    public static var GREGIKEY: Ioctl { Ioctl(rawValue: 0xc0206971) }
    public static var GRESIKEY: Ioctl { Ioctl(rawValue: 0x80206972) }
}

/// sys/net/if_lagg.h
public enum IF_LAGG {
    public static var SIOCGLAGGPORT: Ioctl { Ioctl(rawValue: 0xc048698c) }
    public static var SIOCSLAGGPORT: Ioctl { Ioctl(rawValue: 0x8048698d) }
    public static var SIOCSLAGGDELPORT: Ioctl { Ioctl(rawValue: 0x8048698e) }
    public static var SIOCGLAGG: Ioctl { Ioctl(rawValue: 0xc050698f) }
    public static var SIOCSLAGG: Ioctl { Ioctl(rawValue: 0x80506990) }
    public static var SIOCGLAGGFLAGS: Ioctl { Ioctl(rawValue: 0xc0146991) }
    public static var SIOCSLAGGHASH: Ioctl { Ioctl(rawValue: 0x80146992) }
    public static var SIOCGLAGGOPTS: Ioctl { Ioctl(rawValue: 0xc0286998) }
    public static var SIOCSLAGGOPTS: Ioctl { Ioctl(rawValue: 0x80286999) }
}

/// sys/net/if_tap.h
public enum IF_TAP {
    public static var TAPSVNETHDR: Ioctl { Ioctl(rawValue: 0x8004745b) }
    public static var TAPGVNETHDR: Ioctl { Ioctl(rawValue: 0x4004745e) }
    public static var VMIO_SIOCSIFFLAGS: Ioctl { Ioctl(rawValue: 0x20045600) }
    public static var VMIO_SIOCSKEEP: Ioctl { Ioctl(rawValue: 0x20005601) }
    public static var VMIO_SIOCSIFBR: Ioctl { Ioctl(rawValue: 0x20005602) }
    public static var VMIO_SIOCSLADRF: Ioctl { Ioctl(rawValue: 0x20005603) }
    public static var VMIO_SIOCSETMACADDR: Ioctl { Ioctl(rawValue: 0x20005604) }
    public static var VMIO_SIOCPORT: Ioctl { Ioctl(rawValue: 0x20005605) }
    public static var VMIO_SIOCBRIDGE: Ioctl { Ioctl(rawValue: 0x20005606) }
    public static var VMIO_SIOCNETIF: Ioctl { Ioctl(rawValue: 0x20005607) }
}

/// sys/net/if_tun.h
public enum IF_TUN {
    public static var TUNSDEBUG: Ioctl { Ioctl(rawValue: 0x8004745a) }
    public static var TUNGDEBUG: Ioctl { Ioctl(rawValue: 0x40047459) }
    public static var TUNSIFINFO: Ioctl { Ioctl(rawValue: 0x8008745b) }
    public static var TUNGIFINFO: Ioctl { Ioctl(rawValue: 0x4008745c) }
    public static var TUNSLMODE: Ioctl { Ioctl(rawValue: 0x8004745d) }
    public static var TUNGIFNAME: Ioctl { Ioctl(rawValue: 0x4020745d) }
    public static var TUNSIFMODE: Ioctl { Ioctl(rawValue: 0x8004745e) }
    public static var TUNSIFPID: Ioctl { Ioctl(rawValue: 0x2000745f) }
    public static var TUNSIFHEAD: Ioctl { Ioctl(rawValue: 0x80047460) }
    public static var TUNGIFHEAD: Ioctl { Ioctl(rawValue: 0x40047461) }
    public static var TUNSTRANSIENT: Ioctl { Ioctl(rawValue: 0x80047462) }
    public static var TUNGTRANSIENT: Ioctl { Ioctl(rawValue: 0x40047463) }
}

/// sys/netinet6/in6_var.h
public enum IN6_VAR {
    public static var SIOCSIFADDR_IN6: Ioctl { Ioctl(rawValue: 0x8120690c) }
    public static var SIOCGIFADDR_IN6: Ioctl { Ioctl(rawValue: 0xc1206921) }
    public static var SIOCGIFDSTADDR_IN6: Ioctl { Ioctl(rawValue: 0xc1206922) }
    public static var SIOCGIFNETMASK_IN6: Ioctl { Ioctl(rawValue: 0xc1206925) }
    public static var SIOCDIFADDR_IN6: Ioctl { Ioctl(rawValue: 0x81206919) }
    public static var OSIOCAIFADDR_IN6: Ioctl { Ioctl(rawValue: 0x8080691a) }
    public static var SIOCAIFADDR_IN6: Ioctl { Ioctl(rawValue: 0x8088691b) }
    public static var SIOCSIFPHYADDR_IN6: Ioctl { Ioctl(rawValue: 0x80886946) }
    public static var SIOCGIFPSRCADDR_IN6: Ioctl { Ioctl(rawValue: 0xc1206947) }
    public static var SIOCGIFPDSTADDR_IN6: Ioctl { Ioctl(rawValue: 0xc1206948) }
    public static var SIOCGIFAFLAG_IN6: Ioctl { Ioctl(rawValue: 0xc1206949) }
    public static var SIOCGIFINFO_IN6: Ioctl { Ioctl(rawValue: 0xc048696c) }
    public static var SIOCSIFINFO_IN6: Ioctl { Ioctl(rawValue: 0xc048696d) }
    public static var SIOCSNDFLUSH_IN6: Ioctl { Ioctl(rawValue: 0xc120694d) }
    public static var SIOCGNBRINFO_IN6: Ioctl { Ioctl(rawValue: 0xc038694e) }
    public static var SIOCSPFXFLUSH_IN6: Ioctl { Ioctl(rawValue: 0xc120694f) }
    public static var SIOCSRTRFLUSH_IN6: Ioctl { Ioctl(rawValue: 0xc1206950) }
    public static var SIOCGIFALIFETIME_IN6: Ioctl { Ioctl(rawValue: 0xc1206951) }
    public static var SIOCGIFSTAT_IN6: Ioctl { Ioctl(rawValue: 0xc1206953) }
    public static var SIOCGIFSTAT_ICMP6: Ioctl { Ioctl(rawValue: 0xc1206954) }
    public static var SIOCSDEFIFACE_IN6: Ioctl { Ioctl(rawValue: 0xc0186955) }
    public static var SIOCGDEFIFACE_IN6: Ioctl { Ioctl(rawValue: 0xc0186956) }
    public static var SIOCSIFINFO_FLAGS: Ioctl { Ioctl(rawValue: 0xc0486957) }
    public static var SIOCSSCOPE6: Ioctl { Ioctl(rawValue: 0x81206958) }
    public static var SIOCGSCOPE6: Ioctl { Ioctl(rawValue: 0xc1206959) }
    public static var SIOCGSCOPE6DEF: Ioctl { Ioctl(rawValue: 0xc120695a) }
    public static var SIOCSIFPREFIX_IN6: Ioctl { Ioctl(rawValue: 0x80406964) }
    public static var SIOCGIFPREFIX_IN6: Ioctl { Ioctl(rawValue: 0xc0406965) }
    public static var SIOCDIFPREFIX_IN6: Ioctl { Ioctl(rawValue: 0x80406966) }
    public static var SIOCAIFPREFIX_IN6: Ioctl { Ioctl(rawValue: 0x80606967) }
    public static var SIOCCIFPREFIX_IN6: Ioctl { Ioctl(rawValue: 0x80606968) }
    public static var SIOCSGIFPREFIX_IN6: Ioctl { Ioctl(rawValue: 0x80606969) }
    public static var SIOCGETSGCNT_IN6: Ioctl { Ioctl(rawValue: 0xc050756a) }
    public static var SIOCGETMIFCNT_IN6: Ioctl { Ioctl(rawValue: 0xc028756b) }
    public static var SIOCAADDRCTL_POLICY: Ioctl { Ioctl(rawValue: 0x8048756c) }
    public static var SIOCDADDRCTL_POLICY: Ioctl { Ioctl(rawValue: 0x8048756d) }
}

/// sys/security/audit/audit_ioctl.h
public enum AUDIT_IOCTL {
    public static var AUDITPIPE_GET_QLEN: Ioctl { Ioctl(rawValue: 0x40044101) }
    public static var AUDITPIPE_GET_QLIMIT: Ioctl { Ioctl(rawValue: 0x40044102) }
    public static var AUDITPIPE_SET_QLIMIT: Ioctl { Ioctl(rawValue: 0x80044103) }
    public static var AUDITPIPE_GET_QLIMIT_MIN: Ioctl { Ioctl(rawValue: 0x40044104) }
    public static var AUDITPIPE_GET_QLIMIT_MAX: Ioctl { Ioctl(rawValue: 0x40044105) }
    public static var AUDITPIPE_GET_PRESELECT_FLAGS: Ioctl { Ioctl(rawValue: 0x40084106) }
    public static var AUDITPIPE_SET_PRESELECT_FLAGS: Ioctl { Ioctl(rawValue: 0x80084107) }
    public static var AUDITPIPE_GET_PRESELECT_NAFLAGS: Ioctl { Ioctl(rawValue: 0x40084108) }
    public static var AUDITPIPE_SET_PRESELECT_NAFLAGS: Ioctl { Ioctl(rawValue: 0x80084109) }
    public static var AUDITPIPE_GET_PRESELECT_AUID: Ioctl { Ioctl(rawValue: 0x400c410a) }
    public static var AUDITPIPE_SET_PRESELECT_AUID: Ioctl { Ioctl(rawValue: 0x800c410b) }
    public static var AUDITPIPE_DELETE_PRESELECT_AUID: Ioctl { Ioctl(rawValue: 0x8004410c) }
    public static var AUDITPIPE_FLUSH_PRESELECT_AUID: Ioctl { Ioctl(rawValue: 0x2000410d) }
    public static var AUDITPIPE_GET_PRESELECT_MODE: Ioctl { Ioctl(rawValue: 0x4004410e) }
    public static var AUDITPIPE_SET_PRESELECT_MODE: Ioctl { Ioctl(rawValue: 0x8004410f) }
    public static var AUDITPIPE_FLUSH: Ioctl { Ioctl(rawValue: 0x20004110) }
    public static var AUDITPIPE_GET_MAXAUDITDATA: Ioctl { Ioctl(rawValue: 0x40044111) }
    public static var AUDITPIPE_GET_INSERTS: Ioctl { Ioctl(rawValue: 0x40084164) }
    public static var AUDITPIPE_GET_READS: Ioctl { Ioctl(rawValue: 0x40084165) }
    public static var AUDITPIPE_GET_DROPS: Ioctl { Ioctl(rawValue: 0x40084166) }
    public static var AUDITPIPE_GET_TRUNCATES: Ioctl { Ioctl(rawValue: 0x40084167) }
}

/// sys/sys/bus.h
public enum BUS {
    public static var DEV_ATTACH: Ioctl { Ioctl(rawValue: 0x80984401) }
    public static var DEV_DETACH: Ioctl { Ioctl(rawValue: 0x80984402) }
    public static var DEV_ENABLE: Ioctl { Ioctl(rawValue: 0x80984403) }
    public static var DEV_DISABLE: Ioctl { Ioctl(rawValue: 0x80984404) }
    public static var DEV_SUSPEND: Ioctl { Ioctl(rawValue: 0x80984405) }
    public static var DEV_RESUME: Ioctl { Ioctl(rawValue: 0x80984406) }
    public static var DEV_SET_DRIVER: Ioctl { Ioctl(rawValue: 0x80984407) }
    public static var DEV_CLEAR_DRIVER: Ioctl { Ioctl(rawValue: 0x80984408) }
    public static var DEV_RESCAN: Ioctl { Ioctl(rawValue: 0x80984409) }
    public static var DEV_DELETE: Ioctl { Ioctl(rawValue: 0x8098440a) }
    public static var DEV_FREEZE: Ioctl { Ioctl(rawValue: 0x8098440b) }
    public static var DEV_THAW: Ioctl { Ioctl(rawValue: 0x8098440c) }
    public static var DEV_RESET: Ioctl { Ioctl(rawValue: 0x8098440d) }
    public static var DEV_GET_PATH: Ioctl { Ioctl(rawValue: 0xc098440e) }
}

/// sys/sys/consio.h
public enum CONSIO {
    public static var KDGETMODE: Ioctl { Ioctl(rawValue: 0x40044b09) }
    public static var KDSETMODE: Ioctl { Ioctl(rawValue: 0x20044b0a) }
    public static var KDSBORDER: Ioctl { Ioctl(rawValue: 0x20044b0d) }
    public static var KDRASTER: Ioctl { Ioctl(rawValue: 0x800c4b64) }
    public static var GIO_SCRNMAP: Ioctl { Ioctl(rawValue: 0x41006b02) }
    public static var PIO_SCRNMAP: Ioctl { Ioctl(rawValue: 0x81006b03) }
    public static var GIO_ATTR: Ioctl { Ioctl(rawValue: 0x40046100) }
    public static var GIO_COLOR: Ioctl { Ioctl(rawValue: 0x40046300) }
    public static var CONS_CURRENT: Ioctl { Ioctl(rawValue: 0x40046301) }
    public static var CONS_GET: Ioctl { Ioctl(rawValue: 0x40046302) }
    public static var CONS_IO: Ioctl { Ioctl(rawValue: 0x20006303) }
    public static var CONS_BLANKTIME: Ioctl { Ioctl(rawValue: 0x80046304) }
    public static var CONS_SSAVER: Ioctl { Ioctl(rawValue: 0x80206305) }
    public static var CONS_GSAVER: Ioctl { Ioctl(rawValue: 0xc0206306) }
    public static var CONS_CURSORTYPE: Ioctl { Ioctl(rawValue: 0x80046307) }
    public static var CONS_BELLTYPE: Ioctl { Ioctl(rawValue: 0x80046308) }
    public static var CONS_HISTORY: Ioctl { Ioctl(rawValue: 0x80046309) }
    public static var CONS_CLRHIST: Ioctl { Ioctl(rawValue: 0x2000630a) }
    public static var CONS_MOUSECTL: Ioctl { Ioctl(rawValue: 0xc014630a) }
    public static var CONS_IDLE: Ioctl { Ioctl(rawValue: 0x4004630b) }
    public static var CONS_SAVERMODE: Ioctl { Ioctl(rawValue: 0x8004630c) }
    public static var CONS_SAVERSTART: Ioctl { Ioctl(rawValue: 0x8004630d) }
    public static var CONS_GETCURSORSHAPE: Ioctl { Ioctl(rawValue: 0xc00c630e) }
    public static var CONS_SETCURSORSHAPE: Ioctl { Ioctl(rawValue: 0x800c630f) }
    public static var PIO_FONT8x8: Ioctl { Ioctl(rawValue: 0x88006340) }
    public static var GIO_FONT8x8: Ioctl { Ioctl(rawValue: 0x48006341) }
    public static var PIO_FONT8x14: Ioctl { Ioctl(rawValue: 0x8e006342) }
    public static var GIO_FONT8x14: Ioctl { Ioctl(rawValue: 0x4e006343) }
    public static var PIO_FONT8x16: Ioctl { Ioctl(rawValue: 0x90006344) }
    public static var GIO_FONT8x16: Ioctl { Ioctl(rawValue: 0x50006345) }
    public static var PIO_VFONT: Ioctl { Ioctl(rawValue: 0x80486346) }
    public static var GIO_VFONT: Ioctl { Ioctl(rawValue: 0x40486347) }
    public static var PIO_VFONT_DEFAULT: Ioctl { Ioctl(rawValue: 0x20006348) }
    public static var CONS_GETINFO: Ioctl { Ioctl(rawValue: 0xc0186349) }
    public static var CONS_GETVERS: Ioctl { Ioctl(rawValue: 0x4004634a) }
    public static var CONS_CURRENTADP: Ioctl { Ioctl(rawValue: 0x40046364) }
    public static var CONS_ADPINFO: Ioctl { Ioctl(rawValue: 0xc0d06365) }
    public static var CONS_MODEINFO: Ioctl { Ioctl(rawValue: 0xc0c06366) }
    public static var CONS_FINDMODE: Ioctl { Ioctl(rawValue: 0xc0c06367) }
    public static var CONS_SETWINORG: Ioctl { Ioctl(rawValue: 0x20046368) }
    public static var CONS_SETKBD: Ioctl { Ioctl(rawValue: 0x2004636e) }
    public static var CONS_RELKBD: Ioctl { Ioctl(rawValue: 0x2000636f) }
    public static var CONS_SCRSHOT: Ioctl { Ioctl(rawValue: 0xc0186369) }
    public static var CONS_GETTERM: Ioctl { Ioctl(rawValue: 0xc0686370) }
    public static var CONS_SETTERM: Ioctl { Ioctl(rawValue: 0x80686371) }
    public static var VT_OPENQRY: Ioctl { Ioctl(rawValue: 0x40047601) }
    public static var VT_SETMODE: Ioctl { Ioctl(rawValue: 0x80087602) }
    public static var VT_GETMODE: Ioctl { Ioctl(rawValue: 0x40087603) }
    public static var VT_RELDISP: Ioctl { Ioctl(rawValue: 0x20047604) }
    public static var VT_ACTIVATE: Ioctl { Ioctl(rawValue: 0x20047605) }
    public static var VT_WAITACTIVE: Ioctl { Ioctl(rawValue: 0x20047606) }
    public static var VT_GETACTIVE: Ioctl { Ioctl(rawValue: 0x40047607) }
    public static var VT_GETINDEX: Ioctl { Ioctl(rawValue: 0x40047608) }
    public static var VT_LOCKSWITCH: Ioctl { Ioctl(rawValue: 0x80047609) }
    public static var SW_B40x25: Ioctl { Ioctl(rawValue: 0x20005300) }
    public static var SW_C40x25: Ioctl { Ioctl(rawValue: 0x20005301) }
    public static var SW_B80x25: Ioctl { Ioctl(rawValue: 0x20005302) }
    public static var SW_C80x25: Ioctl { Ioctl(rawValue: 0x20005303) }
    public static var SW_BG320: Ioctl { Ioctl(rawValue: 0x20005304) }
    public static var SW_CG320: Ioctl { Ioctl(rawValue: 0x20005305) }
    public static var SW_BG640: Ioctl { Ioctl(rawValue: 0x20005306) }
    public static var SW_EGAMONO80x25: Ioctl { Ioctl(rawValue: 0x20005307) }
    public static var SW_CG320_D: Ioctl { Ioctl(rawValue: 0x2000530d) }
    public static var SW_CG640_E: Ioctl { Ioctl(rawValue: 0x2000530e) }
    public static var SW_EGAMONOAPA: Ioctl { Ioctl(rawValue: 0x2000530f) }
    public static var SW_CG640x350: Ioctl { Ioctl(rawValue: 0x20005310) }
    public static var SW_ENH_MONOAPA2: Ioctl { Ioctl(rawValue: 0x20005311) }
    public static var SW_ENH_CG640: Ioctl { Ioctl(rawValue: 0x20005312) }
    public static var SW_ENH_B40x25: Ioctl { Ioctl(rawValue: 0x20005313) }
    public static var SW_ENH_C40x25: Ioctl { Ioctl(rawValue: 0x20005314) }
    public static var SW_ENH_B80x25: Ioctl { Ioctl(rawValue: 0x20005315) }
    public static var SW_ENH_C80x25: Ioctl { Ioctl(rawValue: 0x20005316) }
    public static var SW_ENH_B80x43: Ioctl { Ioctl(rawValue: 0x20005370) }
    public static var SW_ENH_C80x43: Ioctl { Ioctl(rawValue: 0x20005371) }
    public static var SW_MCAMODE: Ioctl { Ioctl(rawValue: 0x200053ff) }
    public static var SW_VGA_C40x25: Ioctl { Ioctl(rawValue: 0x20005317) }
    public static var SW_VGA_C80x25: Ioctl { Ioctl(rawValue: 0x20005318) }
    public static var SW_VGA_C80x30: Ioctl { Ioctl(rawValue: 0x20005320) }
    public static var SW_VGA_C80x50: Ioctl { Ioctl(rawValue: 0x2000531e) }
    public static var SW_VGA_C80x60: Ioctl { Ioctl(rawValue: 0x20005322) }
    public static var SW_VGA_M80x25: Ioctl { Ioctl(rawValue: 0x20005319) }
    public static var SW_VGA_M80x30: Ioctl { Ioctl(rawValue: 0x20005321) }
    public static var SW_VGA_M80x50: Ioctl { Ioctl(rawValue: 0x2000531f) }
    public static var SW_VGA_M80x60: Ioctl { Ioctl(rawValue: 0x20005323) }
    public static var SW_VGA11: Ioctl { Ioctl(rawValue: 0x2000531a) }
    public static var SW_BG640x480: Ioctl { Ioctl(rawValue: 0x2000531a) }
    public static var SW_VGA12: Ioctl { Ioctl(rawValue: 0x2000531b) }
    public static var SW_CG640x480: Ioctl { Ioctl(rawValue: 0x2000531b) }
    public static var SW_VGA13: Ioctl { Ioctl(rawValue: 0x2000531c) }
    public static var SW_VGA_CG320: Ioctl { Ioctl(rawValue: 0x2000531c) }
    public static var SW_VGA_CG640: Ioctl { Ioctl(rawValue: 0x20005324) }
    public static var SW_VGA_MODEX: Ioctl { Ioctl(rawValue: 0x20005325) }
    public static var SW_VGA_C90x25: Ioctl { Ioctl(rawValue: 0x20005328) }
    public static var SW_VGA_M90x25: Ioctl { Ioctl(rawValue: 0x20005329) }
    public static var SW_VGA_C90x30: Ioctl { Ioctl(rawValue: 0x2000532a) }
    public static var SW_VGA_M90x30: Ioctl { Ioctl(rawValue: 0x2000532b) }
    public static var SW_VGA_C90x43: Ioctl { Ioctl(rawValue: 0x2000532c) }
    public static var SW_VGA_M90x43: Ioctl { Ioctl(rawValue: 0x2000532d) }
    public static var SW_VGA_C90x50: Ioctl { Ioctl(rawValue: 0x2000532e) }
    public static var SW_VGA_M90x50: Ioctl { Ioctl(rawValue: 0x2000532f) }
    public static var SW_VGA_C90x60: Ioctl { Ioctl(rawValue: 0x20005330) }
    public static var SW_VGA_M90x60: Ioctl { Ioctl(rawValue: 0x20005331) }
    public static var SW_TEXT_80x25: Ioctl { Ioctl(rawValue: 0x200053c8) }
    public static var SW_TEXT_80x30: Ioctl { Ioctl(rawValue: 0x200053c9) }
    public static var SW_TEXT_80x43: Ioctl { Ioctl(rawValue: 0x200053ca) }
    public static var SW_TEXT_80x50: Ioctl { Ioctl(rawValue: 0x200053cb) }
    public static var SW_TEXT_80x60: Ioctl { Ioctl(rawValue: 0x200053cc) }
    public static var SW_TEXT_132x25: Ioctl { Ioctl(rawValue: 0x200053cd) }
    public static var SW_TEXT_132x30: Ioctl { Ioctl(rawValue: 0x200053ce) }
    public static var SW_TEXT_132x43: Ioctl { Ioctl(rawValue: 0x200053cf) }
    public static var SW_TEXT_132x50: Ioctl { Ioctl(rawValue: 0x200053d0) }
    public static var SW_TEXT_132x60: Ioctl { Ioctl(rawValue: 0x200053d1) }
    public static var SW_VESA_CG640x400: Ioctl { Ioctl(rawValue: 0x20005600) }
    public static var SW_VESA_CG640x480: Ioctl { Ioctl(rawValue: 0x20005601) }
    public static var SW_VESA_800x600: Ioctl { Ioctl(rawValue: 0x20005602) }
    public static var SW_VESA_CG800x600: Ioctl { Ioctl(rawValue: 0x20005603) }
    public static var SW_VESA_1024x768: Ioctl { Ioctl(rawValue: 0x20005604) }
    public static var SW_VESA_CG1024x768: Ioctl { Ioctl(rawValue: 0x20005605) }
    public static var SW_VESA_1280x1024: Ioctl { Ioctl(rawValue: 0x20005606) }
    public static var SW_VESA_CG1280x1024: Ioctl { Ioctl(rawValue: 0x20005607) }
    public static var SW_VESA_C80x60: Ioctl { Ioctl(rawValue: 0x20005608) }
    public static var SW_VESA_C132x25: Ioctl { Ioctl(rawValue: 0x20005609) }
    public static var SW_VESA_C132x43: Ioctl { Ioctl(rawValue: 0x2000560a) }
    public static var SW_VESA_C132x50: Ioctl { Ioctl(rawValue: 0x2000560b) }
    public static var SW_VESA_C132x60: Ioctl { Ioctl(rawValue: 0x2000560c) }
    public static var SW_VESA_32K_320: Ioctl { Ioctl(rawValue: 0x2000560d) }
    public static var SW_VESA_64K_320: Ioctl { Ioctl(rawValue: 0x2000560e) }
    public static var SW_VESA_FULL_320: Ioctl { Ioctl(rawValue: 0x2000560f) }
    public static var SW_VESA_32K_640: Ioctl { Ioctl(rawValue: 0x20005610) }
    public static var SW_VESA_64K_640: Ioctl { Ioctl(rawValue: 0x20005611) }
    public static var SW_VESA_FULL_640: Ioctl { Ioctl(rawValue: 0x20005612) }
    public static var SW_VESA_32K_800: Ioctl { Ioctl(rawValue: 0x20005613) }
    public static var SW_VESA_64K_800: Ioctl { Ioctl(rawValue: 0x20005614) }
    public static var SW_VESA_FULL_800: Ioctl { Ioctl(rawValue: 0x20005615) }
    public static var SW_VESA_32K_1024: Ioctl { Ioctl(rawValue: 0x20005616) }
    public static var SW_VESA_64K_1024: Ioctl { Ioctl(rawValue: 0x20005617) }
    public static var SW_VESA_FULL_1024: Ioctl { Ioctl(rawValue: 0x20005618) }
    public static var SW_VESA_32K_1280: Ioctl { Ioctl(rawValue: 0x20005619) }
    public static var SW_VESA_64K_1280: Ioctl { Ioctl(rawValue: 0x2000561a) }
    public static var SW_VESA_FULL_1280: Ioctl { Ioctl(rawValue: 0x2000561b) }
}

/// sys/sys/cpuctl.h
public enum CPUCTL {
    public static var CPUCTL_RDMSR: Ioctl { Ioctl(rawValue: 0xc0106301) }
    public static var CPUCTL_WRMSR: Ioctl { Ioctl(rawValue: 0xc0106302) }
    public static var CPUCTL_CPUID: Ioctl { Ioctl(rawValue: 0xc0146303) }
    public static var CPUCTL_UPDATE: Ioctl { Ioctl(rawValue: 0xc0106304) }
    public static var CPUCTL_MSRSBIT: Ioctl { Ioctl(rawValue: 0xc0106305) }
    public static var CPUCTL_MSRCBIT: Ioctl { Ioctl(rawValue: 0xc0106306) }
    public static var CPUCTL_CPUID_COUNT: Ioctl { Ioctl(rawValue: 0xc0186307) }
    public static var CPUCTL_EVAL_CPU_FEATURES: Ioctl { Ioctl(rawValue: 0x20006308) }
}

/// sys/sys/disk.h
public enum DISK {
    public static var DIOCGSECTORSIZE: Ioctl { Ioctl(rawValue: 0x40046480) }
    public static var DIOCGMEDIASIZE: Ioctl { Ioctl(rawValue: 0x40086481) }
    public static var DIOCGFWSECTORS: Ioctl { Ioctl(rawValue: 0x40046482) }
    public static var DIOCGFWHEADS: Ioctl { Ioctl(rawValue: 0x40046483) }
    public static var DIOCGFLUSH: Ioctl { Ioctl(rawValue: 0x20006487) }
    public static var DIOCGDELETE: Ioctl { Ioctl(rawValue: 0x80106488) }
    public static var DIOCGIDENT: Ioctl { Ioctl(rawValue: 0x41006489) }
    public static var DIOCGPROVIDERNAME: Ioctl { Ioctl(rawValue: 0x4400648a) }
    public static var DIOCGSTRIPESIZE: Ioctl { Ioctl(rawValue: 0x4008648b) }
    public static var DIOCGSTRIPEOFFSET: Ioctl { Ioctl(rawValue: 0x4008648c) }
    public static var DIOCGPHYSPATH: Ioctl { Ioctl(rawValue: 0x4400648d) }
    public static var DIOCGATTR: Ioctl { Ioctl(rawValue: 0xc148648e) }
    public static var DIOCZONECMD: Ioctl { Ioctl(rawValue: 0xc080648f) }
    public static var DIOCSKERNELDUMP: Ioctl { Ioctl(rawValue: 0x80986491) }
    public static var DIOCGKERNELDUMP: Ioctl { Ioctl(rawValue: 0xc0986492) }
}

/// sys/sys/diskmbr.h
public enum DISKMBR {
    public static var DIOCSMBR: Ioctl { Ioctl(rawValue: 0x82004d81) }
}

/// sys/sys/efiio.h
public enum EFIIO {
    public static var EFIIOC_GET_TABLE: Ioctl { Ioctl(rawValue: 0xc0284501) }
    public static var EFIIOC_GET_TIME: Ioctl { Ioctl(rawValue: 0x40104502) }
    public static var EFIIOC_SET_TIME: Ioctl { Ioctl(rawValue: 0x80104503) }
    public static var EFIIOC_VAR_GET: Ioctl { Ioctl(rawValue: 0xc0384504) }
    public static var EFIIOC_VAR_NEXT: Ioctl { Ioctl(rawValue: 0xc0384505) }
    public static var EFIIOC_VAR_SET: Ioctl { Ioctl(rawValue: 0xc0384506) }
    public static var EFIIOC_GET_WAKETIME: Ioctl { Ioctl(rawValue: 0x40144507) }
    public static var EFIIOC_SET_WAKETIME: Ioctl { Ioctl(rawValue: 0x80144508) }
}

/// sys/sys/fbio.h
public enum FBIO {
    public static var FBIOGTYPE: Ioctl { Ioctl(rawValue: 0x40184600) }
    public static var FBIOPUTCMAP: Ioctl { Ioctl(rawValue: 0x80204603) }
    public static var FBIOGETCMAP: Ioctl { Ioctl(rawValue: 0x80204604) }
    public static var FBIO_ADAPTER: Ioctl { Ioctl(rawValue: 0x40044664) }
    public static var FBIO_ADPTYPE: Ioctl { Ioctl(rawValue: 0x40044665) }
    public static var FBIO_ADPINFO: Ioctl { Ioctl(rawValue: 0x40d04666) }
    public static var FBIO_MODEINFO: Ioctl { Ioctl(rawValue: 0xc0c04667) }
    public static var FBIO_FINDMODE: Ioctl { Ioctl(rawValue: 0xc0c04668) }
    public static var FBIO_GETMODE: Ioctl { Ioctl(rawValue: 0x40044669) }
    public static var FBIO_SETMODE: Ioctl { Ioctl(rawValue: 0x8004466a) }
    public static var FBIO_GETWINORG: Ioctl { Ioctl(rawValue: 0x4004466b) }
    public static var FBIO_SETWINORG: Ioctl { Ioctl(rawValue: 0x8004466c) }
    public static var FBIO_GETDISPSTART: Ioctl { Ioctl(rawValue: 0x4008466d) }
    public static var FBIO_SETDISPSTART: Ioctl { Ioctl(rawValue: 0x8008466e) }
    public static var FBIO_GETLINEWIDTH: Ioctl { Ioctl(rawValue: 0x4004466f) }
    public static var FBIO_SETLINEWIDTH: Ioctl { Ioctl(rawValue: 0x80044670) }
    public static var FBIO_GETPALETTE: Ioctl { Ioctl(rawValue: 0x80284671) }
    public static var FBIO_SETPALETTE: Ioctl { Ioctl(rawValue: 0x80284672) }
    public static var FBIO_BLANK: Ioctl { Ioctl(rawValue: 0x80044673) }
    public static var FBIO_GETRGBOFFS: Ioctl { Ioctl(rawValue: 0x400c4674) }
}

/// sys/sys/filio.h
public enum FILIO {
    public static var FIOCLEX: Ioctl { Ioctl(rawValue: 0x20006601) }
    public static var FIONCLEX: Ioctl { Ioctl(rawValue: 0x20006602) }
    public static var FIONREAD: Ioctl { Ioctl(rawValue: 0x4004667f) }
    public static var FIONBIO: Ioctl { Ioctl(rawValue: 0x8004667e) }
    public static var FIOASYNC: Ioctl { Ioctl(rawValue: 0x8004667d) }
    public static var FIOSETOWN: Ioctl { Ioctl(rawValue: 0x8004667c) }
    public static var FIOGETOWN: Ioctl { Ioctl(rawValue: 0x4004667b) }
    public static var FIODTYPE: Ioctl { Ioctl(rawValue: 0x4004667a) }
    public static var FIOGETLBA: Ioctl { Ioctl(rawValue: 0x40046679) }
    public static var FIODGNAME: Ioctl { Ioctl(rawValue: 0x80106678) }
    public static var FIONWRITE: Ioctl { Ioctl(rawValue: 0x40046677) }
    public static var FIONSPACE: Ioctl { Ioctl(rawValue: 0x40046676) }
    public static var FIOSEEKDATA: Ioctl { Ioctl(rawValue: 0xc0086661) }
    public static var FIOSEEKHOLE: Ioctl { Ioctl(rawValue: 0xc0086662) }
    public static var FIOBMAP2: Ioctl { Ioctl(rawValue: 0xc0106663) }
    public static var FIOSSHMLPGCNF: Ioctl { Ioctl(rawValue: 0x80306664) }
    public static var FIOGSHMLPGCNF: Ioctl { Ioctl(rawValue: 0x40306665) }
}

/// sys/sys/kbio.h
public enum KBIO {
    public static var KDGKBMODE: Ioctl { Ioctl(rawValue: 0x40044b06) }
    public static var KDSKBMODE: Ioctl { Ioctl(rawValue: 0x20044b07) }
    public static var KDMKTONE: Ioctl { Ioctl(rawValue: 0x20044b08) }
    public static var KDGKBSTATE: Ioctl { Ioctl(rawValue: 0x40044b13) }
    public static var KDSKBSTATE: Ioctl { Ioctl(rawValue: 0x20044b14) }
    public static var KDENABIO: Ioctl { Ioctl(rawValue: 0x20004b3c) }
    public static var KDDISABIO: Ioctl { Ioctl(rawValue: 0x20004b3d) }
    public static var KIOCSOUND: Ioctl { Ioctl(rawValue: 0x20044b3f) }
    public static var KDGKBTYPE: Ioctl { Ioctl(rawValue: 0x40044b40) }
    public static var KDGETLED: Ioctl { Ioctl(rawValue: 0x40044b41) }
    public static var KDSETLED: Ioctl { Ioctl(rawValue: 0x20044b42) }
    public static var KDSETRAD: Ioctl { Ioctl(rawValue: 0x20044b43) }
    public static var KBADDKBD: Ioctl { Ioctl(rawValue: 0x80244b44) }
    public static var KBRELKBD: Ioctl { Ioctl(rawValue: 0x80244b45) }
    public static var KDGKBINFO: Ioctl { Ioctl(rawValue: 0x40244b65) }
    public static var KDSETREPEAT: Ioctl { Ioctl(rawValue: 0x80084b66) }
    public static var KDGETREPEAT: Ioctl { Ioctl(rawValue: 0x40084b67) }
    public static var GETFKEY: Ioctl { Ioctl(rawValue: 0xc0146b00) }
    public static var SETFKEY: Ioctl { Ioctl(rawValue: 0xc0146b01) }
    public static var GIO_KEYMAP: Ioctl { Ioctl(rawValue: 0x20006b06) }
    public static var PIO_KEYMAP: Ioctl { Ioctl(rawValue: 0x20006b07) }
    public static var GIO_DEADKEYMAP: Ioctl { Ioctl(rawValue: 0x20006b08) }
    public static var PIO_DEADKEYMAP: Ioctl { Ioctl(rawValue: 0x20006b09) }
    public static var GIO_KEYMAPENT: Ioctl { Ioctl(rawValue: 0xc0286b0a) }
    public static var PIO_KEYMAPENT: Ioctl { Ioctl(rawValue: 0x80286b0b) }
}

/// sys/sys/mdioctl.h
public enum MDIOCTL {
    public static var MDIOCATTACH: Ioctl { Ioctl(rawValue: 0xc1c06d00) }
    public static var MDIOCDETACH: Ioctl { Ioctl(rawValue: 0xc1c06d01) }
    public static var MDIOCQUERY: Ioctl { Ioctl(rawValue: 0xc1c06d02) }
    public static var MDIOCRESIZE: Ioctl { Ioctl(rawValue: 0xc1c06d04) }
}

/// sys/sys/memrange.h
public enum MEMRANGE {
    public static var MEMRANGE_GET: Ioctl { Ioctl(rawValue: 0xc0106d32) }
    public static var MEMRANGE_SET: Ioctl { Ioctl(rawValue: 0x80106d33) }
    public static var MEM_EXTRACT_PADDR: Ioctl { Ioctl(rawValue: 0xc0406d34) }
    public static var MEM_KERNELDUMP: Ioctl { Ioctl(rawValue: 0x80206d35) }
}

/// sys/sys/pciio.h
public enum PCIIO {
    public static var PCIOCREAD: Ioctl { Ioctl(rawValue: 0xc0147002) }
    public static var PCIOCWRITE: Ioctl { Ioctl(rawValue: 0xc0147003) }
    public static var PCIOCATTACHED: Ioctl { Ioctl(rawValue: 0xc0147004) }
    public static var PCIOCGETBAR: Ioctl { Ioctl(rawValue: 0xc0207006) }
    public static var PCIOCLISTVPD: Ioctl { Ioctl(rawValue: 0xc0187007) }
    public static var PCIOCBARMMAP: Ioctl { Ioctl(rawValue: 0xc0307008) }
    public static var PCIOCBARIO: Ioctl { Ioctl(rawValue: 0xc01c7009) }
    public static var PCIOCGETCONF: Ioctl { Ioctl(rawValue: 0xc030700a) }
}

/// sys/sys/power.h
public enum POWER {
    public static var PIOTRANSITION: Ioctl { Ioctl(rawValue: 0x80045401) }
}

/// sys/sys/sockio.h
public enum SOCKIO {
    public static var SIOCSHIWAT: Ioctl { Ioctl(rawValue: 0x80047300) }
    public static var SIOCGHIWAT: Ioctl { Ioctl(rawValue: 0x40047301) }
    public static var SIOCSLOWAT: Ioctl { Ioctl(rawValue: 0x80047302) }
    public static var SIOCGLOWAT: Ioctl { Ioctl(rawValue: 0x40047303) }
    public static var SIOCATMARK: Ioctl { Ioctl(rawValue: 0x40047307) }
    public static var SIOCSPGRP: Ioctl { Ioctl(rawValue: 0x80047308) }
    public static var SIOCGPGRP: Ioctl { Ioctl(rawValue: 0x40047309) }
    public static var SIOCGETVIFCNT: Ioctl { Ioctl(rawValue: 0xc028720f) }
    public static var SIOCGETSGCNT: Ioctl { Ioctl(rawValue: 0xc0207210) }
    public static var SIOCSIFADDR: Ioctl { Ioctl(rawValue: 0x8020690c) }
    public static var SIOCGIFADDR: Ioctl { Ioctl(rawValue: 0xc0206921) }
    public static var SIOCSIFDSTADDR: Ioctl { Ioctl(rawValue: 0x8020690e) }
    public static var SIOCGIFDSTADDR: Ioctl { Ioctl(rawValue: 0xc0206922) }
    public static var SIOCSIFFLAGS: Ioctl { Ioctl(rawValue: 0x80206910) }
    public static var SIOCGIFFLAGS: Ioctl { Ioctl(rawValue: 0xc0206911) }
    public static var SIOCGIFBRDADDR: Ioctl { Ioctl(rawValue: 0xc0206923) }
    public static var SIOCSIFBRDADDR: Ioctl { Ioctl(rawValue: 0x80206913) }
    public static var SIOCGIFCONF: Ioctl { Ioctl(rawValue: 0xc0106924) }
    public static var SIOCGIFNETMASK: Ioctl { Ioctl(rawValue: 0xc0206925) }
    public static var SIOCSIFNETMASK: Ioctl { Ioctl(rawValue: 0x80206916) }
    public static var SIOCGIFMETRIC: Ioctl { Ioctl(rawValue: 0xc0206917) }
    public static var SIOCSIFMETRIC: Ioctl { Ioctl(rawValue: 0x80206918) }
    public static var SIOCDIFADDR: Ioctl { Ioctl(rawValue: 0x80206919) }
    public static var OSIOCAIFADDR: Ioctl { Ioctl(rawValue: 0x8040691a) }
    public static var SIOCSIFCAP: Ioctl { Ioctl(rawValue: 0x8020691e) }
    public static var SIOCGIFCAP: Ioctl { Ioctl(rawValue: 0xc020691f) }
    public static var SIOCGIFINDEX: Ioctl { Ioctl(rawValue: 0xc0206920) }
    public static var SIOCGIFMAC: Ioctl { Ioctl(rawValue: 0xc0206926) }
    public static var SIOCSIFMAC: Ioctl { Ioctl(rawValue: 0x80206927) }
    public static var SIOCSIFNAME: Ioctl { Ioctl(rawValue: 0x80206928) }
    public static var SIOCSIFDESCR: Ioctl { Ioctl(rawValue: 0x80206929) }
    public static var SIOCGIFDESCR: Ioctl { Ioctl(rawValue: 0xc020692a) }
    public static var SIOCAIFADDR: Ioctl { Ioctl(rawValue: 0x8044692b) }
    public static var SIOCGIFDATA: Ioctl { Ioctl(rawValue: 0x8020692c) }
    public static var SIOCGIFALIAS: Ioctl { Ioctl(rawValue: 0xc044692d) }
    public static var SIOCADDMULTI: Ioctl { Ioctl(rawValue: 0x80206931) }
    public static var SIOCDELMULTI: Ioctl { Ioctl(rawValue: 0x80206932) }
    public static var SIOCGIFMTU: Ioctl { Ioctl(rawValue: 0xc0206933) }
    public static var SIOCSIFMTU: Ioctl { Ioctl(rawValue: 0x80206934) }
    public static var SIOCGIFPHYS: Ioctl { Ioctl(rawValue: 0xc0206935) }
    public static var SIOCSIFPHYS: Ioctl { Ioctl(rawValue: 0x80206936) }
    public static var SIOCSIFMEDIA: Ioctl { Ioctl(rawValue: 0xc0206937) }
    public static var SIOCGIFMEDIA: Ioctl { Ioctl(rawValue: 0xc0306938) }
    public static var SIOCSIFGENERIC: Ioctl { Ioctl(rawValue: 0x80206939) }
    public static var SIOCGIFGENERIC: Ioctl { Ioctl(rawValue: 0xc020693a) }
    public static var SIOCGIFSTATUS: Ioctl { Ioctl(rawValue: 0xc331693b) }
    public static var SIOCSIFLLADDR: Ioctl { Ioctl(rawValue: 0x8020693c) }
    public static var SIOCGI2C: Ioctl { Ioctl(rawValue: 0xc020693d) }
    public static var SIOCGHWADDR: Ioctl { Ioctl(rawValue: 0xc020693e) }
    public static var SIOCGI2CPB: Ioctl { Ioctl(rawValue: 0xc0206940) }
    public static var SIOCSIFPHYADDR: Ioctl { Ioctl(rawValue: 0x80446946) }
    public static var SIOCGIFPSRCADDR: Ioctl { Ioctl(rawValue: 0xc0206947) }
    public static var SIOCGIFPDSTADDR: Ioctl { Ioctl(rawValue: 0xc0206948) }
    public static var SIOCDIFPHYADDR: Ioctl { Ioctl(rawValue: 0x80206949) }
    public static var SIOCGPRIVATE_0: Ioctl { Ioctl(rawValue: 0xc0206950) }
    public static var SIOCGPRIVATE_1: Ioctl { Ioctl(rawValue: 0xc0206951) }
    public static var SIOCSIFVNET: Ioctl { Ioctl(rawValue: 0xc020695a) }
    public static var SIOCSIFRVNET: Ioctl { Ioctl(rawValue: 0xc020695b) }
    public static var SIOCGIFFIB: Ioctl { Ioctl(rawValue: 0xc020695c) }
    public static var SIOCSIFFIB: Ioctl { Ioctl(rawValue: 0x8020695d) }
    public static var SIOCGTUNFIB: Ioctl { Ioctl(rawValue: 0xc020695e) }
    public static var SIOCSTUNFIB: Ioctl { Ioctl(rawValue: 0x8020695f) }
    public static var SIOCSDRVSPEC: Ioctl { Ioctl(rawValue: 0x8028697b) }
    public static var SIOCGDRVSPEC: Ioctl { Ioctl(rawValue: 0xc028697b) }
    public static var SIOCIFCREATE: Ioctl { Ioctl(rawValue: 0xc020697a) }
    public static var SIOCIFCREATE2: Ioctl { Ioctl(rawValue: 0xc020697c) }
    public static var SIOCIFDESTROY: Ioctl { Ioctl(rawValue: 0x80206979) }
    public static var SIOCIFGCLONERS: Ioctl { Ioctl(rawValue: 0xc0106978) }
    public static var SIOCAIFGROUP: Ioctl { Ioctl(rawValue: 0x80286987) }
    public static var SIOCGIFGROUP: Ioctl { Ioctl(rawValue: 0xc0286988) }
    public static var SIOCDIFGROUP: Ioctl { Ioctl(rawValue: 0x80286989) }
    public static var SIOCGIFGMEMB: Ioctl { Ioctl(rawValue: 0xc028698a) }
    public static var SIOCGIFXMEDIA: Ioctl { Ioctl(rawValue: 0xc030698b) }
    public static var SIOCGIFRSSKEY: Ioctl { Ioctl(rawValue: 0xc0946996) }
    public static var SIOCGIFRSSHASH: Ioctl { Ioctl(rawValue: 0xc0186997) }
    public static var SIOCGLANPCP: Ioctl { Ioctl(rawValue: 0xc0206998) }
    public static var SIOCSLANPCP: Ioctl { Ioctl(rawValue: 0x80206999) }
    public static var SIOCGIFDOWNREASON: Ioctl { Ioctl(rawValue: 0xc058699a) }
    public static var SIOCSIFCAPNV: Ioctl { Ioctl(rawValue: 0x8020699b) }
    public static var SIOCGIFCAPNV: Ioctl { Ioctl(rawValue: 0xc020699c) }
    public static var SIOCGUMBINFO: Ioctl { Ioctl(rawValue: 0xc020699d) }
    public static var SIOCSUMBPARAM: Ioctl { Ioctl(rawValue: 0x8020699e) }
    public static var SIOCGUMBPARAM: Ioctl { Ioctl(rawValue: 0xc020699f) }
}

/// sys/sys/ttycom.h
public enum TTYCOM {
    public static var TIOCEXCL: Ioctl { Ioctl(rawValue: 0x2000740d) }
    public static var TIOCNXCL: Ioctl { Ioctl(rawValue: 0x2000740e) }
    public static var TIOCGPTN: Ioctl { Ioctl(rawValue: 0x4004740f) }
    public static var TIOCFLUSH: Ioctl { Ioctl(rawValue: 0x80047410) }
    public static var TIOCGETA: Ioctl { Ioctl(rawValue: 0x402c7413) }
    public static var TIOCSETA: Ioctl { Ioctl(rawValue: 0x802c7414) }
    public static var TIOCSETAW: Ioctl { Ioctl(rawValue: 0x802c7415) }
    public static var TIOCSETAF: Ioctl { Ioctl(rawValue: 0x802c7416) }
    public static var TIOCGETD: Ioctl { Ioctl(rawValue: 0x4004741a) }
    public static var TIOCSETD: Ioctl { Ioctl(rawValue: 0x8004741b) }
    public static var TIOCPTMASTER: Ioctl { Ioctl(rawValue: 0x2000741c) }
    public static var TIOCGDRAINWAIT: Ioctl { Ioctl(rawValue: 0x40047456) }
    public static var TIOCSDRAINWAIT: Ioctl { Ioctl(rawValue: 0x80047457) }
    public static var TIOCTIMESTAMP: Ioctl { Ioctl(rawValue: 0x40107459) }
    public static var TIOCDRAIN: Ioctl { Ioctl(rawValue: 0x2000745e) }
    public static var TIOCSIG: Ioctl { Ioctl(rawValue: 0x2004745f) }
    public static var TIOCEXT: Ioctl { Ioctl(rawValue: 0x80047460) }
    public static var TIOCSCTTY: Ioctl { Ioctl(rawValue: 0x20007461) }
    public static var TIOCCONS: Ioctl { Ioctl(rawValue: 0x80047462) }
    public static var TIOCGSID: Ioctl { Ioctl(rawValue: 0x40047463) }
    public static var TIOCSTAT: Ioctl { Ioctl(rawValue: 0x20007465) }
    public static var TIOCUCNTL: Ioctl { Ioctl(rawValue: 0x80047466) }
    public static var TIOCSWINSZ: Ioctl { Ioctl(rawValue: 0x80087467) }
    public static var TIOCGWINSZ: Ioctl { Ioctl(rawValue: 0x40087468) }
    public static var TIOCMGET: Ioctl { Ioctl(rawValue: 0x4004746a) }
    public static var TIOCMBIC: Ioctl { Ioctl(rawValue: 0x8004746b) }
    public static var TIOCMBIS: Ioctl { Ioctl(rawValue: 0x8004746c) }
    public static var TIOCMSET: Ioctl { Ioctl(rawValue: 0x8004746d) }
    public static var TIOCSTART: Ioctl { Ioctl(rawValue: 0x2000746e) }
    public static var TIOCSTOP: Ioctl { Ioctl(rawValue: 0x2000746f) }
    public static var TIOCPKT: Ioctl { Ioctl(rawValue: 0x80047470) }
    public static var TIOCNOTTY: Ioctl { Ioctl(rawValue: 0x20007471) }
    public static var TIOCSTI: Ioctl { Ioctl(rawValue: 0x80017472) }
    public static var TIOCOUTQ: Ioctl { Ioctl(rawValue: 0x40047473) }
    public static var TIOCSPGRP: Ioctl { Ioctl(rawValue: 0x80047476) }
    public static var TIOCGPGRP: Ioctl { Ioctl(rawValue: 0x40047477) }
    public static var TIOCCDTR: Ioctl { Ioctl(rawValue: 0x20007478) }
    public static var TIOCSDTR: Ioctl { Ioctl(rawValue: 0x20007479) }
    public static var TIOCCBRK: Ioctl { Ioctl(rawValue: 0x2000747a) }
    public static var TIOCSBRK: Ioctl { Ioctl(rawValue: 0x2000747b) }
}
