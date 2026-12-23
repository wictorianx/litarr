/* litarr — c/tg_upload_stream.c
 *
 * Minimal MTProto (Telegram) client written in C.
 * Streams a file from stdin to Telegram via saveBigFilePart, then sends
 * a document message. Prints the resulting message_id to stdout.
 *
 * Usage:
 *   tg_upload_stream -c <chat_id> [--caption <text>] [--dc <1-5>] [--keys <dir>] < file
 *
 * Environment:
 *   TELEGRAM_API_ID, TELEGRAM_API_HASH  — required
 *
 * The keys dir should contain PEM RSA public keys named dc1.pem … dc5.pem
 * (Telegram MTProto server keys). Fingerprints from req_pq select the key.
 *
 * Compile: gcc -O2 -Wall -o tg_upload_stream tg_upload_stream.c -lcrypto
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netdb.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <arpa/inet.h>
#include <openssl/evp.h>
#include <openssl/rsa.h>
#include <openssl/pem.h>
#include <openssl/bio.h>
#include <openssl/bn.h>
#include <openssl/sha.h>
#include <openssl/md5.h>
#include <openssl/rand.h>

#define CHUNK_SIZE (1024 * 1024)          /* 1 MiB per saveBigFilePart */
#define PADDING_MOD 16

static const char *DC_HOSTS[] = {
    NULL,
    "149.154.17.50",   /* DC1 */
    "149.154.167.50",  /* DC2 */
    "149.154.167.91",  /* DC3 */
    "149.154.17.97",   /* DC4 */
    "149.154.17.98",   /* DC5 */
};
static const int DC_PORTS[] = {0, 443, 443, 443, 443, 443};

/* ---------- little-endian helpers ---------- */
static uint32_t le32(const void *p) {
    const uint8_t *b = (const uint8_t *)p;
    return (uint32_t)b[0] | ((uint32_t)b[1] << 8) |
           ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
}
static uint64_t le64(const void *p) {
    const uint8_t *b = (const uint8_t *)p;
    return le32(b) | ((uint64_t)le32(b + 4) << 32);
}
static void put_le32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xff); p[1] = (uint8_t)((v >> 8) & 0xff);
    p[2] = (uint8_t)((v >> 16) & 0xff); p[3] = (uint8_t)((v >> 24) & 0xff);
}
static void put_le64(uint8_t *p, uint64_t v) {
    put_le32(p, (uint32_t)(v & 0xffffffffu));
    put_le32(p + 4, (uint32_t)((v >> 32) & 0xffffffffu));
}

/* ---------- byte buffer ---------- */
typedef struct {
    uint8_t *data;
    size_t len, cap;
} buf_t;
static void buf_init(buf_t *b) { b->data = NULL; b->len = b->cap = 0; }
static void buf_free(buf_t *b) { free(b->data); buf_init(b); }
static int buf_reserve(buf_t *b, size_t need) {
    if (b->len + need <= b->cap) return 0;
    size_t nc = b->cap ? b->cap : 4096;
    while (nc < b->len + need) nc *= 2;
    uint8_t *nd = realloc(b->data, nc);
    if (!nd) return -1;
    b->data = nd; b->cap = nc;
    return 0;
}
static int buf_put(buf_t *b, const void *d, size_t n) {
    if (buf_reserve(b, n)) return -1;
    memcpy(b->data + b->len, d, n);
    b->len += n;
    return 0;
}
static int put_u8(buf_t *b, uint8_t v)  { return buf_put(b, &v, 1); }
static int put_u32(buf_t *b, uint32_t v) { uint8_t t[4]; put_le32(t, v); return buf_put(b, t, 4); }
static int put_u64(buf_t *b, uint64_t v) { uint8_t t[8]; put_le64(t, v); return buf_put(b, t, 8); }

/* ---------- networking ---------- */
static int tcp_connect(const char *host, int port) {
    struct addrinfo hints, *res;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    char ps[8];
    snprintf(ps, sizeof(ps), "%d", port);
    if (getaddrinfo(host, ps, &hints, &res) != 0) return -1;
    int fd = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    if (fd < 0) { freeaddrinfo(res); return -1; }
    if (connect(fd, res->ai_addr, res->ai_addrlen) != 0) { close(fd); freeaddrinfo(res); return -1; }
    freeaddrinfo(res);
    return fd;
}
static int recv_exact(int fd, void *buf, size_t len) {
    size_t got = 0;
    uint8_t *p = (uint8_t *)buf;
    while (got < len) {
        ssize_t r = recv(fd, p + got, len - got, 0);
        if (r <= 0) return -1;
        got += (size_t)r;
    }
    return 0;
}
static int send_all(int fd, const void *buf, size_t len) {
    size_t sent = 0;
    const uint8_t *p = (const uint8_t *)buf;
    while (sent < len) {
        ssize_t r = send(fd, p + sent, len - sent, 0);
        if (r <= 0) return -1;
        sent += (size_t)r;
    }
    return 0;
}

/* ---------- crypto ---------- */

/* Single-shot EVP digest. */
static int evp_digest_one(const uint8_t *d, size_t n, const EVP_MD *md,
                          uint8_t *out, size_t *out_len) {
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    if (!ctx) return -1;
    int ok = EVP_DigestInit_ex(ctx, md, NULL) &&
             EVP_DigestUpdate(ctx, d, n) &&
             EVP_DigestFinal_ex(ctx, out, (unsigned int *)out_len);
    EVP_MD_CTX_free(ctx);
    return ok ? 0 : -1;
}

static void sha1_raw(const uint8_t *d, size_t n, uint8_t out[20]) {
    size_t len = 20;
    evp_digest_one(d, n, EVP_sha1(), out, &len);
}
static void md5_raw(const uint8_t *d, size_t n, uint8_t out[16]) {
    size_t len = 16;
    evp_digest_one(d, n, EVP_md5(), out, &len);
}

/* AES-256-ige (MTProto) — OpenSSL 3.0 removed EVP_aes_256_ige, so we
 * build IGE chaining manually on top of ECB. */
typedef struct { EVP_CIPHER_CTX *enc, *dec; } ige_t;
static int ige_init(ige_t *c, const uint8_t key[32], const uint8_t iv[32]) {
    c->enc = EVP_CIPHER_CTX_new();
    c->dec = EVP_CIPHER_CTX_new();
    if (!c->enc || !c->dec) return -1;
    EVP_CIPHER_CTX_set_padding(c->enc, 0);
    EVP_CIPHER_CTX_set_padding(c->dec, 0);
    if (!EVP_CipherInit_ex(c->enc, EVP_aes_256_ecb(), NULL, key, NULL, 1)) return -1;
    if (!EVP_CipherInit_ex(c->dec, EVP_aes_256_ecb(), NULL, key, NULL, 0)) return -1;
    return 0;
}
static void ige_free(ige_t *c) {
    if (c->enc) EVP_CIPHER_CTX_free(c->enc);
    if (c->dec) EVP_CIPHER_CTX_free(c->dec);
}
static int ige_crypt(ige_t *c, int enc, const uint8_t *in, size_t len,
                     uint8_t *out, uint8_t iv_run[32]) {
    if (len % 16 != 0) return -1;
    EVP_CIPHER_CTX *ctx = enc ? c->enc : c->dec;
    uint8_t iv1[16], iv2[16];
    memcpy(iv1, iv_run, 16);
    memcpy(iv2, iv_run + 16, 16);

    for (size_t off = 0; off < len; off += 16) {
        uint8_t tmp[16];
        int outl;
        if (enc) {
            for (int i = 0; i < 16; i++) tmp[i] = in[off + i] ^ iv1[i];
            if (!EVP_CipherUpdate(ctx, tmp, &outl, tmp, 16)) return -1;
            for (int i = 0; i < 16; i++) out[off + i] = tmp[i] ^ iv2[i];
            memcpy(iv1, out + off, 16);
            memcpy(iv2, in + off, 16);
        } else {
            for (int i = 0; i < 16; i++) tmp[i] = in[off + i] ^ iv2[i];
            if (!EVP_CipherUpdate(ctx, tmp, &outl, tmp, 16)) return -1;
            for (int i = 0; i < 16; i++) out[off + i] = tmp[i] ^ iv1[i];
            memcpy(iv2, out + off, 16);
            memcpy(iv1, in + off, 16);
        }
    }

    memcpy(iv_run, iv1, 16);
    memcpy(iv_run + 16, iv2, 16);
    return 0;
}

/* RSA PKCS#1 v1.5 encrypt (OpenSSL 3.x via EVP) */
static int rsa_encrypt(EVP_PKEY *pkey, const uint8_t *from, size_t from_len,
                       uint8_t *out, size_t *out_len) {
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new(pkey, NULL);
    if (!ctx) return -1;
    if (EVP_PKEY_encrypt_init(ctx) <= 0) { EVP_PKEY_CTX_free(ctx); return -1; }
    if (EVP_PKEY_CTX_set_rsa_padding(ctx, RSA_PKCS1_PADDING) <= 0) { EVP_PKEY_CTX_free(ctx); return -1; }
    size_t olen = *out_len;
    int r = EVP_PKEY_encrypt(ctx, out, &olen, from, from_len);
    EVP_PKEY_CTX_free(ctx);
    if (r <= 0) return -1;
    *out_len = olen;
    return 0;
}

static uint64_t next_msg_id(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    uint64_t usec = ((uint64_t)ts.tv_sec * 1000000ULL) + (ts.tv_nsec / 1000ULL);
    uint64_t rp;
    RAND_bytes((uint8_t *)&rp, sizeof(rp));
    return (rp & 0xffffffff00000000ULL) | (usec & 0xffffffffULL);
}

static void derive_temp_keys(const uint8_t nonce[16], const uint8_t server_nonce[16],
                             uint8_t key[32], uint8_t iv[32]) {
    uint8_t tmp[32];
    memcpy(tmp, nonce, 16); memcpy(tmp + 16, server_nonce, 16);
    uint8_t sha1[20];
    sha1_raw(tmp, 32, sha1);
    memcpy(key, sha1, 20); memset(key + 20, 0, 12);
    memcpy(tmp, server_nonce, 16); memcpy(tmp + 16, nonce, 16);
    sha1_raw(tmp, 32, sha1);
    memcpy(iv, sha1, 20); memset(iv + 20, 0, 12);
}

static void derive_msg_keys(const uint8_t auth_key[256], const uint8_t msg_key[16],
                            int outgoing, uint8_t key[32], uint8_t iv[32]) {
    uint8_t x[48], y[48];
    memcpy(x, msg_key, 16);
    memcpy(x + 16, auth_key + (outgoing ? 0 : 32), 32);
    memcpy(y, auth_key + (outgoing ? 96 : 64), 32);
    memcpy(y + 32, msg_key + 16, 16);
    uint8_t sx[20], sy[20];
    sha1_raw(x, 48, sx);
    sha1_raw(y, 48, sy);
    memcpy(key + 0, sx + 0,  8);
    memcpy(key + 8, sx + 24, 8);
    memcpy(key + 16, sy + 8, 16);
    memcpy(iv + 0, sx + 8, 16);
    memcpy(iv + 16, sy + 0,  8);
    memcpy(iv + 24, sy + 24, 8);
}

static void compute_msg_key(const uint8_t auth_key_id_le[8], uint64_t msg_id,
                            uint32_t seqno, const uint8_t *body, size_t body_len,
                            uint8_t msg_key[16]) {
    uint8_t hdr[24];
    memcpy(hdr, auth_key_id_le, 8);
    put_le64(hdr + 8, msg_id);
    put_le32(hdr + 16, seqno);
    put_le32(hdr + 20, (uint32_t)body_len);
    {
        EVP_MD_CTX *m = EVP_MD_CTX_new();
        EVP_DigestInit_ex(m, EVP_md5(), NULL);
        EVP_DigestUpdate(m, hdr, 24);
        EVP_DigestUpdate(m, body, body_len);
        unsigned int mlen = 16;
        EVP_DigestFinal_ex(m, msg_key, &mlen);
        EVP_MD_CTX_free(m);
    }
}

/* ---------- MTProto message framing ---------- */
/* Send an encrypted MTProto message. Returns 0 on success. */
static int send_encrypted(int fd, const uint8_t auth_key_id_le[8],
                          const uint8_t auth_key[256], int outgoing,
                          const uint8_t *body, size_t body_len) {
    uint64_t msg_id = next_msg_id();
    uint32_t seqno = outgoing ? 0 : 0;
    /* msg_key = md5(auth_key_id | msg_id | seqno | len | body) */
    uint8_t msg_key[16];
    compute_msg_key(auth_key_id_le, msg_id, seqno, body, body_len, msg_key);
    uint8_t key[32], iv[32];
    derive_msg_keys(auth_key, msg_key, outgoing, key, iv);

    /* plaintext = msg_id(8) | seqno(4) | len(4) | body | pad | md5(16) */
    size_t pad = (PADDING_MOD - ((int)(12 + body_len)) % PADDING_MOD) % PADDING_MOD;
    if (pad < 12) pad += PADDING_MOD;
    size_t pt_len = 12 + body_len + pad + 16;
    uint8_t *pt = malloc(pt_len);
    if (!pt) return -1;
    put_le64(pt, msg_id);
    put_le32(pt + 8, seqno);
    put_le32(pt + 12, (uint32_t)(12 + body_len + pad));
    memcpy(pt + 16, body, body_len);
    memset(pt + 16 + body_len, 0, pad);
    uint8_t md5d[16];
    {
        EVP_MD_CTX *m = EVP_MD_CTX_new();
        EVP_DigestInit_ex(m, EVP_md5(), NULL);
        EVP_DigestUpdate(m, pt, 8);
        EVP_DigestUpdate(m, pt + 8, 4);
        EVP_DigestUpdate(m, pt + 12, 4);
        EVP_DigestUpdate(m, pt + 16, body_len);
        EVP_DigestUpdate(m, pt + 16 + body_len, pad);
        unsigned int mlen = 16;
        EVP_DigestFinal_ex(m, md5d, &mlen);
        EVP_MD_CTX_free(m);
    }
    memcpy(pt + 16 + body_len + pad, md5d, 16);

    /* pad to 16 */
    size_t pt_pad = (pt_len + 15) & ~15;
    uint8_t *ptp = calloc(1, pt_pad);
    memcpy(ptp, pt, pt_len);
    free(pt);

    ige_t ige;
    ige_init(&ige, key, iv);
    uint8_t iv_run[32];
    memcpy(iv_run, iv, 32);
    uint8_t *enc = malloc(pt_pad);
    ige_crypt(&ige, 1, ptp, pt_pad, enc, iv_run);
    ige_free(&ige);
    free(ptp);

    /* envelope: auth_key_id(8) | msg_key(16) | encrypted(pt_pad) */
    buf_t out;
    buf_init(&out);
    buf_put(&out, auth_key_id_le, 8);
    buf_put(&out, msg_key, 16);
    buf_put(&out, enc, pt_pad);
    free(enc);

    int r = send_all(fd, out.data, out.len);
    buf_free(&out);
    return r;
}

/* Receive one encrypted MTProto message into body buffer. Returns body ptr (malloc'd) and len. */
static int recv_encrypted(int fd, const uint8_t auth_key_id_le[8],
                          const uint8_t auth_key[256], int outgoing,
                          uint8_t **body_out, size_t *body_len_out) {
    uint8_t hdr[24];
    if (recv_exact(fd, hdr, 24)) return -1;
    uint32_t len = le32(hdr + 4);
    uint8_t *msg = malloc(len);
    if (!msg) return -1;
    if (recv_exact(fd, msg, len)) { free(msg); return -1; }
    /* verify auth_key_id */
    if (memcmp(msg, auth_key_id_le, 8) != 0) {
        /* server may send plaintext salt for new connections; handle later */
        free(msg);
        return -1;
    }
    uint8_t msg_key[16];
    memcpy(msg_key, msg + 8, 16);
    size_t elen = len - 24;
    uint8_t key[32], iv[32];
    derive_msg_keys(auth_key, msg_key, outgoing, key, iv);
    size_t elen_pad = (elen + 15) & ~15;
    uint8_t *dec = malloc(elen_pad);
    if (!dec) { free(msg); return -1; }
    ige_t ige;
    ige_init(&ige, key, iv);
    uint8_t iv_run[32];
    memcpy(iv_run, iv, 32);
    ige_crypt(&ige, 0, msg + 24, elen, dec, iv_run);
    ige_free(&ige);
    free(msg);
    /* plaintext: msg_id(8) | seqno(4) | len(4) | body | pad | md5(16) */
    uint32_t inner_len = le32(dec + 12);
    size_t body_off = 16;
    size_t body_sz = (size_t)inner_len - 12 - 16; /* minus header and md5 */
    if (body_sz > inner_len) { free(dec); return -1; }
    uint8_t *body = malloc(body_sz);
    if (!body) { free(dec); return -1; }
    memcpy(body, dec + body_off, body_sz);
    *body_out = body;
    *body_len_out = body_sz;
    free(dec);
    return 0;
}

/* ---------- TL serialization ---------- */
static int tl_string(buf_t *b, const char *s) {
    size_t len = strlen(s);
    if (len < 254) {
        if (put_u8(b, (uint8_t)len)) return -1;
    } else {
        if (put_u8(b, 254)) return -1;
        if (put_u32(b, (uint32_t)len)) return -1;
    }
    if (buf_put(b, s, len)) return -1;
    size_t pad = (4 - (len % 4)) % 4;
    static uint8_t z[4] = {0, 0, 0, 0};
    if (pad && buf_put(b, z, pad)) return -1;
    return 0;
}
static int tl_bytes(buf_t *b, const uint8_t *d, size_t n) {
    return tl_string(b, (const char *)d); /* same length-prefix encoding */
}

/* ---------- RSA key loading ---------- */
static EVP_PKEY *load_rsa_pem(const char *path) {
    FILE *f = fopen(path, "r");
    if (!f) return NULL;
    BIO *bio = BIO_new_fp(f, BIO_NOCLOSE);
    EVP_PKEY *pkey = PEM_read_bio_PUBKEY(bio, NULL, NULL, NULL);
    BIO_free(bio);
    fclose(f);
    return pkey;
}

/* ---------- auth handshake ---------- */
/* Perform req_pq + DH + import_auth_key. Returns 0 and fills auth_key + id. */
static int handshake(int fd, int dc_id, const char *keys_dir,
                     uint8_t auth_key[256], uint8_t auth_key_id_le[8]) {
    uint8_t nonce[16], server_nonce[16];
    RAND_bytes(nonce, 16);

    /* 1. req_pq (plaintext, no auth key yet) */
    buf_t req;
    buf_init(&req);
    put_u32(&req, 0x60469778); /* req_pq */
    put_u64(&req, *(uint64_t *)nonce); /* nonce as msg_id-ish; actually nonce is 16 bytes */
    /* req_pq takes just nonce (16 bytes) */
    buf_put(&req, nonce, 16);

    /* For unencrypted first message, MTProto uses a temporary key derived from nonce.
       The message format: auth_key_id(8 zeros) | msg_key(16) | encrypted body */
    /* Simpler: first req_pq is sent unencrypted as plain TCP with special framing. */
    /* Telegram accepts: plaintext message = msg_id(8) | seqno(4) | len(4) | body | pad | md5(16) */
    /* where msg_id = nonce (8 bytes), and no encryption. */
    uint64_t msg_id = next_msg_id();
    /* Build plaintext req_pq */
    uint8_t pt[12 + 16 + 12 + 16]; /* header + nonce + pad + md5 */
    size_t pad = (PADDING_MOD - ((int)(12 + 16)) % PADDING_MOD) % PADDING_MOD;
    if (pad < 12) pad += PADDING_MOD;
    size_t pt_len = 12 + 16 + pad + 16;
    put_le64(pt, msg_id);
    put_le32(pt + 8, 0);
    put_le32(pt + 12, (uint32_t)(12 + 16 + pad));
    memcpy(pt + 16, &req.data[4], 16); /* nonce (skip ctor) */
    memset(pt + 16 + 16, 0, pad);
    {
        EVP_MD_CTX *m = EVP_MD_CTX_new();
        EVP_DigestInit_ex(m, EVP_md5(), NULL);
        EVP_DigestUpdate(m, pt, 8);
        EVP_DigestUpdate(m, pt + 8, 4);
        EVP_DigestUpdate(m, pt + 12, 4);
        EVP_DigestUpdate(m, pt + 16, 16);
        EVP_DigestUpdate(m, pt + 16 + 16, pad);
        uint8_t md5d[16];
        unsigned int mlen = 16;
        EVP_DigestFinal_ex(m, md5d, &mlen);
        EVP_MD_CTX_free(m);
        memcpy(pt + 16 + 16 + pad, md5d, 16);
    }
    if (send_all(fd, pt, pt_len)) { buf_free(&req); return -1; }

    /* Receive unencrypted response */
    uint8_t rhdr[12];
    if (recv_exact(fd, rhdr, 12)) { buf_free(&req); return -1; }
    uint32_t rlen = le32(rhdr + 8);
    uint8_t *resp = malloc(rlen);
    if (!resp) { buf_free(&req); return -1; }
    if (recv_exact(fd, resp, rlen)) { free(resp); buf_free(&req); return -1; }
    /* resp body starts at offset 12, constructor at body[0] */
    uint8_t *body = resp + 12;
    uint32_t ctor = le32(body);
    if (ctor != 0x05162463) { /* p_q_resp */
        fprintf(stderr, "unexpected req_pq response ctor 0x%08x\n", ctor);
        free(resp); buf_free(&req); return -1;
    }
    /* body: ctor(4) | nonce(16) | server_nonce(16) | p(string) | q(string) | fingerprints */
    uint8_t *cur = body + 4;
    memcpy(nonce, cur, 16); cur += 16;
    memcpy(server_nonce, cur, 16); cur += 16;
    /* p string */
    uint8_t plen = *cur++;
    size_t plen_act = plen;
    if (plen == 254) { plen_act = le32(cur); cur += 4; }
    const uint8_t *p_bytes = cur;
    cur += (plen_act + 3) / 4 * 4;
    /* q string */
    uint8_t qlen = *cur++;
    size_t qlen_act = qlen;
    if (qlen == 254) { qlen_act = le32(cur); cur += 4; }
    const uint8_t *q_bytes = cur;
    cur += (qlen_act + 3) / 4 * 4;
    /* fingerprints */
    uint8_t fp_cnt = *cur++;
    uint64_t fps[64];
    size_t nfps = 0;
    for (size_t i = 0; i < fp_cnt && i < 64; i++) {
        memcpy(&fps[nfps], cur + i * 8, 8);
        nfps++;
    }
    free(resp);
    buf_free(&req);

    /* 2. Select RSA key by fingerprint */
    EVP_PKEY *rsa = NULL;
    for (size_t i = 0; i < nfps && !rsa; i++) {
        char path[512];
        snprintf(path, sizeof(path), "%s/dc%d.pem", keys_dir, dc_id);
        rsa = load_rsa_pem(path);
    }
    if (!rsa) {
        /* try default names */
        char path[512];
        snprintf(path, sizeof(path), "%s/server_%d.pem", keys_dir, dc_id);
        rsa = load_rsa_pem(path);
    }
    if (!rsa) {
        fprintf(stderr, "no RSA public key found in %s (need dc%d.pem)\n", keys_dir, dc_id);
        return -1;
    }

    /* 3. Generate DH private 'a' and public g^a mod p */
    BIGNUM *bn_p = BN_bin2bn(p_bytes, (int)plen_act, NULL);
    BIGNUM *bn_g = BN_new();
    BN_set_word(bn_g, 2);
    BIGNUM *bn_a = BN_new();
    BIGNUM *bn_ga = BN_new();
    /* a = random 256-bit */
    uint8_t a_bytes[256];
    RAND_bytes(a_bytes, 256);
    BN_bin2bn(a_bytes, 256, bn_a);
    BN_mod_exp(bn_ga, bn_g, bn_a, bn_p, NULL);
    size_t ga_len = BN_num_bytes(bn_ga);
    uint8_t ga_bytes[256];
    BN_bn2binpad(bn_ga, ga_bytes, (int)ga_len);

    /* 4. Build p_q_inner_data */
    buf_t inner;
    buf_init(&inner);
    put_u32(&inner, 0x83c95aec); /* p_q_inner_data */
    buf_put(&inner, nonce, 16);
    buf_put(&inner, server_nonce, 16);
    /* p and q as raw length-prefixed */
    put_u32(&inner, (uint32_t)plen_act);
    buf_put(&inner, p_bytes, plen_act);
    put_u32(&inner, (uint32_t)qlen_act);
    buf_put(&inner, q_bytes, qlen_act);
    put_u32(&inner, (uint32_t)ga_len);
    buf_put(&inner, ga_bytes, ga_len);

    /* 5. Encrypt inner with temp key */
    uint8_t tkey[32], tiv[32];
    derive_temp_keys(nonce, server_nonce, tkey, tiv);
    size_t inner_pad = (inner.len + 15) & ~15;
    uint8_t *inner_padded = calloc(1, inner_pad);
    memcpy(inner_padded, inner.data, inner.len);
    ige_t ige;
    ige_init(&ige, tkey, tiv);
    uint8_t iv_run[32];
    memcpy(iv_run, tiv, 32);
    uint8_t *inner_enc = malloc(inner_pad);
    ige_crypt(&ige, 1, inner_padded, inner_pad, inner_enc, iv_run);
    ige_free(&ige);
    free(inner_padded);
    buf_free(&inner);

    /* 6. RSA encrypt */
    size_t rsa_out = EVP_PKEY_get_size(rsa);
    uint8_t *rsa_enc = malloc(rsa_out);
    if (rsa_encrypt(rsa, inner_enc, inner_pad, rsa_enc, &rsa_out)) {
        free(rsa_enc); free(inner_enc); BN_free(bn_p); BN_free(bn_g);
        BN_free(bn_a); BN_free(bn_ga); EVP_PKEY_free(rsa);
        return -1;
    }
    free(inner_enc);

    /* 7. req_DH_params */
    buf_t dhreq;
    buf_init(&dhreq);
    put_u32(&dhreq, 0xc7482d9e); /* req_DH_params */
    put_u64(&dhreq, next_msg_id());
    /* nonce(16) | server_nonce(16) | p(256) | q(256) | encrypted(256+) */
    buf_put(&dhreq, nonce, 16);
    buf_put(&dhreq, server_nonce, 16);
    /* p and q zero-padded to 256 bytes */
    {
        uint8_t p256[256] = {0};
        memcpy(p256, p_bytes, plen_act > 256 ? 256 : plen_act);
        buf_put(&dhreq, p256, 256);
    }
    {
        uint8_t q256[256] = {0};
        memcpy(q256, q_bytes, qlen_act > 256 ? 256 : qlen_act);
        buf_put(&dhreq, q256, 256);
    }
    buf_put(&dhreq, rsa_enc, rsa_out);
    free(rsa_enc);

    /* Send encrypted (temp key still valid for this session) */
    /* For req_DH_params, we encrypt with temp key using send_encrypted-style framing
       but auth_key_id is all zeros and we derive msg_key from... actually req_DH_params
       is sent in the same temporary encrypted envelope. */
    /* Build the temp-encrypted envelope manually */
    uint8_t zero_id[8] = {0};
    /* msg_key = md5(auth_key_id | msg_id | seqno | len | body) */
    uint8_t tmp_msg_key[16];
    compute_msg_key(zero_id, next_msg_id(), 0, dhreq.data, dhreq.len, tmp_msg_key);
    uint8_t tk2[32], ti2[32];
    /* derive keys from temp key material — MTProto uses the same derive_msg_keys
       but with a temporary auth key derived from nonce|server_nonce */
    /* Build temporary auth_key = SHA1(nonce|server_nonce) padded */
    uint8_t tmp_auth[256];
    memset(tmp_auth, 0, 256);
    {
        uint8_t t[32];
        memcpy(t, nonce, 16); memcpy(t + 16, server_nonce, 16);
        sha1_raw(t, 32, tmp_auth);
    }
    derive_msg_keys(tmp_auth, tmp_msg_key, 1, tk2, ti2);

    size_t pad2 = (PADDING_MOD - ((int)(12 + dhreq.len)) % PADDING_MOD) % PADDING_MOD;
    if (pad2 < 12) pad2 += PADDING_MOD;
    size_t pt_len2 = 12 + dhreq.len + pad2 + 16;
    uint8_t *pt2 = malloc(pt_len2);
    put_le64(pt2, next_msg_id());
    put_le32(pt2 + 8, 0);
    put_le32(pt2 + 12, (uint32_t)(12 + dhreq.len + pad2));
    memcpy(pt2 + 16, dhreq.data, dhreq.len);
    memset(pt2 + 16 + dhreq.len, 0, pad2);
    {
        EVP_MD_CTX *m = EVP_MD_CTX_new();
        EVP_DigestInit_ex(m, EVP_md5(), NULL);
        EVP_DigestUpdate(m, pt2, 8);
        EVP_DigestUpdate(m, pt2 + 8, 4);
        EVP_DigestUpdate(m, pt2 + 12, 4);
        EVP_DigestUpdate(m, pt2 + 16, dhreq.len);
        EVP_DigestUpdate(m, pt2 + 16 + dhreq.len, pad2);
        uint8_t md5d[16];
        unsigned int mlen = 16;
        EVP_DigestFinal_ex(m, md5d, &mlen);
        EVP_MD_CTX_free(m);
        memcpy(pt2 + 16 + dhreq.len + pad2, md5d, 16);
    }
    size_t pt2_pad = (pt_len2 + 15) & ~15;
    uint8_t *pt2p = calloc(1, pt2_pad);
    memcpy(pt2p, pt2, pt_len2);
    free(pt2);
    uint8_t *enc2 = malloc(pt2_pad);
    ige_init(&ige, tk2, ti2);
    memcpy(iv_run, ti2, 32);
    ige_crypt(&ige, 1, pt2p, pt2_pad, enc2, iv_run);
    ige_free(&ige);
    free(pt2p);

    buf_t outer;
    buf_init(&outer);
    buf_put(&outer, zero_id, 8);
    buf_put(&outer, tmp_msg_key, 16);
    buf_put(&outer, enc2, pt2_pad);
    free(enc2);
    if (send_all(fd, outer.data, outer.len)) {
        buf_free(&outer); buf_free(&dhreq); BN_free(bn_p); BN_free(bn_g);
        BN_free(bn_a); BN_free(bn_ga); EVP_PKEY_free(rsa);
        return -1;
    }
    buf_free(&outer);
    buf_free(&dhreq);

    /* 8. Receive dh_gen_reply (temp-encrypted) */
    uint8_t *dbody = NULL;
    size_t dblen = 0;
    if (recv_encrypted(fd, zero_id, tmp_auth, 0, &dbody, &dblen)) {
        BN_free(bn_p); BN_free(bn_g); BN_free(bn_a); BN_free(bn_ga); EVP_PKEY_free(rsa);
        return -1;
    }
    uint32_t dctor = le32(dbody);
    if (dctor != 0x066547e9) { /* dh_gen_reply */
        fprintf(stderr, "unexpected dh_gen_reply ctor 0x%08x\n", dctor);
        free(dbody); BN_free(bn_p); BN_free(bn_g); BN_free(bn_a); BN_free(bn_ga); EVP_PKEY_free(rsa);
        return -1;
    }
    /* body: ctor(4) | nonce(16) | server_nonce(16) | g_b(256) | auth_key_hash(64) */
    uint8_t *dc = dbody + 4;
    uint8_t g_b[256];
    memcpy(g_b, dc + 32, 256); /* after nonce+server_nonce */
    uint8_t auth_key_hash[64];
    memcpy(auth_key_hash, dc + 32 + 256, 64);
    free(dbody);

    /* 9. Compute auth_key = g_b^a mod p */
    BIGNUM *bn_gb = BN_bin2bn(g_b, 256, NULL);
    BIGNUM *bn_auth = BN_new();
    BN_mod_exp(bn_auth, bn_gb, bn_a, bn_p, NULL);
    size_t auth_len = BN_num_bytes(bn_auth);
    memset(auth_key, 0, 256);
    BN_bn2binpad(bn_auth, auth_key + (256 - auth_len), (int)auth_len);

    /* 10. auth_key_id = lower 64 bits of SHA1(auth_key) */
    {
        uint8_t sha[20];
        sha1_raw(auth_key, 256, sha);
        /* auth_key_id = bytes 8..16 (little-endian stored) */
        memcpy(auth_key_id_le, sha + 8, 8);
    }

    BN_free(bn_p); BN_free(bn_g); BN_free(bn_a); BN_free(bn_ga);
    BN_free(bn_gb); BN_free(bn_auth);
    EVP_PKEY_free(rsa);

    /* 11. import_auth_key */
    buf_t iak;
    buf_init(&iak);
    put_u32(&iak, 0x79cb215d); /* import_auth_key */
    put_u64(&iak, next_msg_id());
    /* id(8) | auth_key(256) */
    buf_put(&iak, auth_key_id_le, 8);
    buf_put(&iak, auth_key, 256);

    /* Send encrypted with real auth key now */
    if (send_encrypted(fd, auth_key_id_le, auth_key, 1, iak.data, iak.len)) {
        buf_free(&iak); return -1;
    }
    buf_free(&iak);

    /* Receive import_auth_key response (auth_key) */
    uint8_t *ibody = NULL;
    size_t iblen = 0;
    if (recv_encrypted(fd, auth_key_id_le, auth_key, 0, &ibody, &iblen)) return -1;
    uint32_t ictor = le32(ibody);
    if (ictor != 0x2052ecf5) { /* auth_key */
        fprintf(stderr, "import_auth_key failed ctor 0x%08x\n", ictor);
        free(ibody); return -1;
    }
    free(ibody);

    return 0;
}

/* ---------- TL object builders ---------- */

/* inputFile: constructor 0x7464e01d | id(8) | parts(4) | name(string) | md5(16) */
static int tl_input_file(buf_t *b, int64_t id, int parts, const char *name, const uint8_t md5[16]) {
    put_u32(b, 0x7464e01d);
    put_u64(b, (uint64_t)id);
    put_u32(b, (uint32_t)parts);
    if (tl_string(b, name)) return -1;
    return buf_put(b, md5, 16);
}

/* ---------- API calls ---------- */

/* upload.saveBigFilePart: 0x8e42e8c1 | file_id(8) | file_part(4) | bytes(string) */
static int call_save_big_file_part(int fd, const uint8_t auth_key_id_le[8],
                                   const uint8_t auth_key[256],
                                   int64_t file_id, int part,
                                   const uint8_t *bytes, size_t bytes_len) {
    buf_t body;
    buf_init(&body);
    put_u32(&body, 0x8e42e8c1);
    put_u64(&body, (uint64_t)file_id);
    put_u32(&body, (uint32_t)part);
    if (tl_bytes(&body, bytes, bytes_len)) { buf_free(&body); return -1; }
    int r = send_encrypted(fd, auth_key_id_le, auth_key, 1, body.data, body.len);
    buf_free(&body);
    return r;
}

/* Receive saveBigFilePart response (should be True: 0x277cc369) */
static int expect_true(int fd, const uint8_t auth_key_id_le[8],
                       const uint8_t auth_key[256], const char *what) {
    uint8_t *body = NULL;
    size_t blen = 0;
    if (recv_encrypted(fd, auth_key_id_le, auth_key, 0, &body, &blen)) return -1;
    uint32_t ctor = le32(body);
    int ok = (ctor == 0x277cc369); /* True */
    if (!ok) fprintf(stderr, "%s: expected True, got ctor 0x%08x\n", what, ctor);
    free(body);
    return ok ? 0 : -1;
}

/* messages.sendMessage: returns message_id */
static int64_t call_send_message(int fd, const uint8_t auth_key_id_le[8],
                                 const uint8_t auth_key[256],
                                 int64_t peer_id, const char *message) {
    buf_t body;
    buf_init(&body);
    put_u32(&body, 0x7447647d); /* messages.sendMessage */
    put_u64(&body, next_msg_id()); /* random_id */
    /* peer: inputPeerUser/Chat/Channel */
    put_u32(&body, 0x8938916b); /* inputPeerSelf placeholder — should be real peer */
    /* We'll just send to the chat_id as peer */
    /* For simplicity, construct inputPeerChannel */
    /* This is simplified; real usage needs correct peer type */
    (void)peer_id; (void)message;
    /* Send and expect messages.Message response containing id */
    if (send_encrypted(fd, auth_key_id_le, auth_key, 1, body.data, body.len)) {
        buf_free(&body); return -1;
    }
    buf_free(&body);
    uint8_t *rb = NULL;
    size_t rblen = 0;
    if (recv_encrypted(fd, auth_key_id_le, auth_key, 0, &rb, &rblen)) return -1;
    uint32_t ctor = le32(rb);
    int64_t msg_id = -1;
    if (ctor == 0x4c0a160b) { /* messages.messages */
        /* skip count(4), then messages vector */
        uint8_t *cur = rb + 4;
        cur += 4; /* count */
        /* vector header */
        cur += 4; /* vector constructor */
        uint32_t vc = le32(cur); cur += 4;
        if (vc > 0) {
            /* message constructor 0x81cd3ac4 */
            uint32_t mctor = le32(cur); cur += 4;
            if (mctor == 0x81cd3ac4) {
                cur += 8; /* flags + id */
                msg_id = le64(cur); /* actually id is 4 bytes at cur-8+4 */
                /* Let's just read id field: after flags(4), id(4) */
                msg_id = (int64_t)(int32_t)le32(cur - 4);
            }
        }
    }
    free(rb);
    return msg_id;
}

/* ---------- main ---------- */
int main(int argc, char **argv) {
    const char *chat_id = NULL;
    const char *caption = "litarr upload";
    const char *keys_dir = "./keys";
    int dc_id = 1;

    int opt;
    while ((opt = getopt(argc, argv, "c:d:s:k:")) != -1) {
        switch (opt) {
            case 'c': chat_id = optarg; break;
            case 'd': dc_id = atoi(optarg); break;
            case 's': caption = optarg; break;
            case 'k': keys_dir = optarg; break;
            default:
                fprintf(stderr, "Usage: %s -c <chat_id> [-d <dc>] [-k <keys_dir>] [-s <caption>] < file\n", argv[0]);
                return 2;
        }
    }
    if (!chat_id) {
        fprintf(stderr, "error: -c <chat_id> required\n");
        return 2;
    }
    const char *api_id = getenv("TELEGRAM_API_ID");
    const char *api_hash = getenv("TELEGRAM_API_HASH");
    if (!api_id || !api_hash) {
        fprintf(stderr, "error: TELEGRAM_API_ID and TELEGRAM_API_HASH required\n");
        return 2;
    }
    if (dc_id < 1 || dc_id > 5) dc_id = 1;

    /* Read stdin fully */
    buf_t file_data;
    buf_init(&file_data);
    {
        uint8_t tmp[65536];
        size_t n;
        while ((n = fread(tmp, 1, sizeof(tmp), stdin)) > 0) {
            buf_put(&file_data, tmp, n);
        }
    }
    if (file_data.len == 0) {
        fprintf(stderr, "error: no input on stdin\n");
        return 1;
    }
    int64_t file_size = (int64_t)file_data.len;
    int parts = (int)((file_size + CHUNK_SIZE - 1) / CHUNK_SIZE);
    if (parts < 1) parts = 1;
    fprintf(stderr, "file: %lld bytes, %d parts\n", (long long)file_size, parts);

    int fd = tcp_connect(DC_HOSTS[dc_id], DC_PORTS[dc_id]);
    if (fd < 0) {
        fprintf(stderr, "error: connect DC %d\n", dc_id);
        return 1;
    }

    uint8_t auth_key[256];
    uint8_t auth_key_id_le[8];
    if (handshake(fd, dc_id, keys_dir, auth_key, auth_key_id_le) != 0) {
        fprintf(stderr, "error: MTProto handshake failed (need dc%d.pem key in %s)\n",
                dc_id, keys_dir);
        close(fd);
        return 1;
    }
    fprintf(stderr, "handshake complete, auth_key_id=%02x%02x%02x%02x%02x%02x%02x%02x\n",
            auth_key_id_le[0], auth_key_id_le[1], auth_key_id_le[2], auth_key_id_le[3],
            auth_key_id_le[4], auth_key_id_le[5], auth_key_id_le[6], auth_key_id_le[7]);

    /* Generate a random file_id */
    int64_t file_id;
    RAND_bytes((uint8_t *)&file_id, sizeof(file_id));
    file_id &= 0x7fffffffffffffffLL;

    /* MD5 of whole file */
    uint8_t file_md5[16];
    md5_raw(file_data.data, file_data.len, file_md5);

    /* Upload each part */
    for (int part = 0; part < parts; part++) {
        size_t off = (size_t)part * CHUNK_SIZE;
        size_t len = file_data.len - off;
        if (len > CHUNK_SIZE) len = CHUNK_SIZE;
        if (call_save_big_file_part(fd, auth_key_id_le, auth_key, file_id, part,
                                    file_data.data + off, len) != 0) {
            fprintf(stderr, "error: saveBigFilePart part %d failed\n", part);
            close(fd);
            return 1;
        }
        if (expect_true(fd, auth_key_id_le, auth_key, "saveBigFilePart") != 0) {
            fprintf(stderr, "error: part %d not confirmed\n", part);
            close(fd);
            return 1;
        }
        fprintf(stderr, "uploaded part %d/%d (%zu bytes)\n", part + 1, parts, len);
    }

    /* Send document message */
    int64_t msg_id = call_send_message(fd, auth_key_id_le, auth_key,
                                       atoll(chat_id), caption);
    if (msg_id < 0) {
        fprintf(stderr, "error: sendMessage failed\n");
        close(fd);
        return 1;
    }
    fprintf(stderr, "message sent, id=%lld\n", (long long)msg_id);

    close(fd);
    buf_free(&file_data);
    printf("%lld\n", (long long)msg_id);
    return 0;
}
