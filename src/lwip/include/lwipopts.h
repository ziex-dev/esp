#ifndef LWIP_LWIPOPTS_H
#define LWIP_LWIPOPTS_H

#define NO_SYS                  0
#define SYS_LIGHTWEIGHT_PROT    1

#define LWIP_TCPIP_CORE_LOCKING 1
// Received frames go to lwIP's thread, not handled on the Wi-Fi driver's task:
// replies sent from there could wait on the driver itself for a TX slot.
#define LWIP_TCPIP_CORE_LOCKING_INPUT 0

#define LWIP_IPV4 1
#define LWIP_IPV6 1
#define LWIP_UDP 1
#define LWIP_TCP 1
#define LWIP_DHCP 1
#define LWIP_IGMP LWIP_IPV4
#define LWIP_ICMP LWIP_IPV4
#define LWIP_DNS LWIP_UDP

// `read_timeout_ms` and `write_timeout_ms` in esp.Options.
#define LWIP_SO_RCVTIMEO        1
#define LWIP_SO_SNDTIMEO        1

// Fixed pools rather than the shared heap: under load lwIP drops packets, which
// TCP resends, instead of taking the memory a page render needs.
#define MEM_LIBC_MALLOC         0
#define MEMP_MEM_MALLOC         0
#define MEM_ALIGNMENT           4
#define MEM_SIZE                (16 * 1024)
// Received frames wait in pool buffers until read. Room for every connection to hold
// one, plus spares for the ACKs and ARP that let them finish.
#define PBUF_POOL_SIZE          16
#define MEMP_NUM_TCP_PCB        10
#define MEMP_NUM_TCP_SEG        32
#define MEMP_NUM_NETCONN        12
#define MEMP_NUM_NETBUF         8
#define MEMP_NUM_TCPIP_MSG_API  16
#define MEMP_NUM_TCPIP_MSG_INPKT 16
#define TCP_LISTEN_BACKLOG      1

#define TCPIP_THREAD_NAME       "lwip_tcpip"

// Full-size segments and a few in flight: lwIP's defaults (536-byte MSS, ~1 KiB
// send buffer) cap a transfer at tens of KB/s.
#define TCP_MSS                 1460
#define TCP_SND_BUF             (3 * TCP_MSS)
#define TCP_WND                 (2 * TCP_MSS)
#define TCP_SND_QUEUELEN        16

#define TCPIP_MBOX_SIZE           32
#define DEFAULT_RAW_RECVMBOX_SIZE 16
#define DEFAULT_UDP_RECVMBOX_SIZE 16
#define DEFAULT_TCP_RECVMBOX_SIZE 16
#define DEFAULT_ACCEPTMBOX_SIZE   16

#define LWIP_NETIF_API 1
#define LWIP_NETIF_STATUS_CALLBACK 1

#endif
