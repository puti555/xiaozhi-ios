// 最小 ogg 头垫片。
// sbooth 的 opus.framework 里 opusfile.h 会 #include <ogg/ogg.h>，但包内没带 ogg 头，
// 于是 import opus 直接编不过。我们只用编码/解码（opus.h），从不调用 opusfile 的函数，
// 这里只补上它需要的两个类型声明即可让模块编过。
#ifndef XZ_OGG_SHIM_H
#define XZ_OGG_SHIM_H

#include <stdint.h>

typedef int64_t ogg_int64_t;

typedef struct {
    unsigned char *packet;
    long bytes;
    long b_o_s;
    long e_o_s;
    ogg_int64_t granulepos;
    ogg_int64_t packetno;
} ogg_packet;

#endif
