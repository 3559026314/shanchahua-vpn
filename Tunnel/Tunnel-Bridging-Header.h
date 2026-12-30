#ifndef Tunnel_Bridging_Header_h
#define Tunnel_Bridging_Header_h

#include <stdint.h>
#include <sys/socket.h>

// iOS SDK 的 usr/include 里没有 sys/kern_control.h，这里按 Darwin 原始定义补上，
// 让 Swift 侧能用 ctl_info / sockaddr_ctl 去遍历 fd 找 NetworkExtension 的 utun。
#ifndef AF_SYSTEM
#define AF_SYSTEM 32
#endif

struct ctl_info {
    char ctl_name[96];
    uint32_t ctl_id;
};

struct sockaddr_ctl {
    uint8_t sc_len;
    uint8_t sc_family;
    uint16_t ss_sysaddr;
    uint32_t sc_id;
    uint32_t sc_unit;
    uint32_t sc_reserved[5];
};

#endif /* Tunnel_Bridging_Header_h */
