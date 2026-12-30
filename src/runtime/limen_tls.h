/* Limen TLS core, on OpenSSL (1.1.1 or later; 3.x on macOS from Homebrew,
   libssl on Linux). Shared by both backends so they behave and fail alike:
   the native compiler pastes it into programs that use TLS, ahead of
   limen_rt.h, and the interpreter's C stub (src/tls_stubs.c) includes it.

   Everything here is non-blocking: a step either makes progress or says
   which way the socket must become ready (VTLS_WANT_READ / VTLS_WANT_WRITE),
   and the caller parks the task on its poller and tries again. The socket is
   always non-blocking, so no call here can hold up a thread.

   Clients verify the server's certificate chain against the default trust
   store (SSL_CERT_FILE / SSL_CERT_DIR when set, as for every OpenSSL
   program, else the store OpenSSL was built with, else the system's own
   bundle when that store isn't there: a statically linked limen on a Mac
   without Homebrew; an app on iOS asks the system, which has no such file),
   or, through a Net made with `trusting`, against the
   certificates it was given only (a VTlsClient), and its name or IP
   address against the host that was dialled. Through a Net made with
   `presenting`, a client shows a certificate when the server asks for one,
   and through one made with `offering` it offers application protocols
   (ALPN); a server given protocols picks the first of its own the client
   offers. Servers do not ask for client certificates. TLS 1.2 is the
   minimum both ways. */
#include <limits.h>
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/x509v3.h>
#include <dirent.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#ifdef __linux__
#include <sys/syscall.h>
#endif

/* One connection. The lock is held only around a single non-blocking
   OpenSSL call, never while a task waits, so a reader and a writer of the
   same connection can use it from different threads. */
typedef struct VTls {
  SSL *ssl; pthread_mutex_t mu; int server;
  int fd;
  BIO *out;               /* what the session writes to: vtls_out_write */
  char *gather;           /* where records go instead, during one step; NULL else */
  size_t gathered;
  char *held;             /* records the socket had no room for: they go first */
  size_t held_at, held_n; /* the first of them, and how many bytes are left */
  struct VTlsOwn *own;    /* a server's session, once its secrets are known: the records are done here */
  int stuck;              /* OpenSSL has a record that the socket took a part of */
} VTls;

enum { VTLS_READ, VTLS_WRITE, VTLS_HANDSHAKE };
#define VTLS_WANT_READ (-1)
#define VTLS_WANT_WRITE (-2)
#define VTLS_ERROR (-3)
#define VTLS_SENT_NONE (-1000)   /* vtls_write: the socket failed, as errno says */

/* A stream that ends without the peer's close message (close_notify) may
   have been cut short by an attacker, so it is an error with this exact
   message; Net.get accepts it when the response's own framing shows it is
   complete. The interpreter has the same text (Caps.tls_cut). */
#define VTLS_CUT_MSG "tls: the connection was closed without a TLS close message, so the data may be cut short"

static SSL_CTX *vtls_client_ctx;
static char vtls_client_err[256];
static pthread_once_t vtls_once = PTHREAD_ONCE_INIT;

/* "tls: WHAT: reason" from OpenSSL's error queue (or just "tls: WHAT"). */
static void vtls_queue_err(char *err, size_t en, const char *what) {
  unsigned long e = ERR_peek_last_error();
  const char *r = e ? ERR_reason_error_string(e) : NULL;
  if (r) snprintf(err, en, "tls: %s: %s", what, r);
  else snprintf(err, en, "tls: %s", what);
  ERR_clear_error();
}

/* QUIC takes a handshake's secrets and transport parameters from OpenSSL.
   Before 3.5 they come through these hooks, which a context must have before
   a session is made from it (see the end of this file); without one of
   QUIC's sessions they do nothing. */
#if OPENSSL_VERSION_NUMBER < 0x30500000L
#define VQUIC_HOOKS 1
static void vquic_hooks(SSL_CTX *c);
#endif
static void vtls_common(SSL_CTX *c) {
  SSL_CTX_set_min_proto_version(c, TLS1_2_VERSION);
  /* writes may finish part of the data; a retried write may come from a
     moved buffer (the interpreter's strings can move) */
  SSL_CTX_set_mode(c, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
  long opts = SSL_OP_NO_COMPRESSION;
#ifdef SSL_OP_NO_RENEGOTIATION
  opts |= SSL_OP_NO_RENEGOTIATION;
#endif
  SSL_CTX_set_options(c, opts);
#ifdef VQUIC_HOOKS
  vquic_hooks(c);
#endif
}

static void vtls_secret(const SSL *s, const char *line);
static void vtls_seen(int write, int version, int type, const void *buf, size_t n, SSL *s, void *arg);

/* What every client context does: verify the server. */
static void vtls_client_common(SSL_CTX *c) {
  vtls_common(c);
  SSL_CTX_set_verify(c, SSL_VERIFY_PEER, NULL);
}

/* Whether `dir` is a store OpenSSL can look certificates up in: files named
   by hash, "4042bcee.0". A distroless image has the default directory with
   only the bundle in it. */
static int vtls_hashed_dir(const char *dir) {
  DIR *d = opendir(dir);
  if (!d) return 0;
  int found = 0;
  struct dirent *e;
  while (!found && (e = readdir(d))) {
    size_t n = strlen(e->d_name);
    found = n > 2 && e->d_name[n - 2] == '.' && e->d_name[n - 1] >= '0' && e->d_name[n - 1] <= '9';
  }
  closedir(d);
  return found;
}

/* On iOS the certificates an app trusts are the system's to know, those the
   user or a company's profile added too, and are in no file: Security.framework
   answers for a chain. (LIMEN_TLS_ASKS=1 builds this for macOS, to test it.) */
#if defined(__APPLE__)
#include <TargetConditionals.h>
#if !defined(LIMEN_TLS_ASKS) && TARGET_OS_IOS && !TARGET_OS_MACCATALYST
#define LIMEN_TLS_ASKS 1
#endif
#endif
#ifndef LIMEN_TLS_ASKS
#define LIMEN_TLS_ASKS 0
#endif
#if LIMEN_TLS_ASKS
/* What is used of CoreFoundation and Security, written out: their headers
   have names a program's own could clash with. */
typedef const void *VAppleRef;
typedef struct { long version; const void *(*retain)(VAppleRef, const void *); void (*release)(VAppleRef, const void *); VAppleRef (*describe)(const void *); unsigned char (*equal)(const void *, const void *); } VAppleItems;
extern const VAppleItems kCFTypeArrayCallBacks;
extern VAppleRef CFDataCreate(VAppleRef, const unsigned char *, long);
extern VAppleRef CFStringCreateWithCString(VAppleRef, const char *, uint32_t);
extern VAppleRef CFArrayCreateMutable(VAppleRef, long, const VAppleItems *);
extern void CFArrayAppendValue(VAppleRef, const void *);
extern long CFErrorGetCode(VAppleRef);
extern void CFRelease(VAppleRef);
extern VAppleRef SecCertificateCreateWithData(VAppleRef, VAppleRef);
extern VAppleRef SecPolicyCreateSSL(unsigned char, VAppleRef);
extern int32_t SecTrustCreateWithCertificates(VAppleRef, VAppleRef, VAppleRef *);
extern int32_t SecTrustSetNetworkFetchAllowed(VAppleRef, unsigned char);
#include <stdbool.h>
extern bool SecTrustEvaluateWithError(VAppleRef, VAppleRef *);

/* In OpenSSL's words, why the system does not trust the chain in x for a
   server called host (NULL: an address, checked apart); X509_V_OK if it does. */
static int vtls_asked(X509 *leaf, STACK_OF(X509) *chain, const char *host) {
  int why = X509_V_ERR_UNSPECIFIED;
  VAppleRef certs = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks), name = NULL, policy = NULL, trust = NULL, e = NULL;
  int n = chain ? sk_X509_num(chain) : 0;
  for (int i = -1; certs && i < n; i++) {
    X509 *x = i < 0 ? leaf : sk_X509_value(chain, i);
    if (i >= 0 && X509_cmp(x, leaf) == 0) continue;
    unsigned char *der = NULL;
    int len = i2d_X509(x, &der);
    VAppleRef data = len > 0 ? CFDataCreate(NULL, der, len) : NULL;
    VAppleRef cert = data ? SecCertificateCreateWithData(NULL, data) : NULL;
    if (cert) { CFArrayAppendValue(certs, cert); CFRelease(cert); }
    if (data) CFRelease(data);
    OPENSSL_free(der);
    /* what the system can't read of the others it does without */
    if (!cert && i < 0) { CFRelease(certs); return X509_V_ERR_CERT_REJECTED; }
  }
  if (host) name = CFStringCreateWithCString(NULL, host, 0x08000100 /* UTF-8 */);
  if (!host || name) policy = SecPolicyCreateSSL(1, name);
  if (certs && policy && SecTrustCreateWithCertificates(certs, policy, &trust) == 0 && trust) {
    /* (a thread waits here, so not for a server that has a missing
       certificate: other programs of OpenSSL's do without it too) */
    (void)SecTrustSetNetworkFetchAllowed(trust, 0);
    if (SecTrustEvaluateWithError(trust, &e)) why = X509_V_OK;
    else switch (e ? CFErrorGetCode(e) : 0) {
      case -67818: why = X509_V_ERR_CERT_HAS_EXPIRED; break;        /* errSecCertificateExpired */
      case -67819: why = X509_V_ERR_CERT_NOT_YET_VALID; break;      /* errSecCertificateNotValidYet */
      case -67820: why = X509_V_ERR_CERT_REVOKED; break;            /* errSecCertificateRevoked */
      case -67602: why = X509_V_ERR_HOSTNAME_MISMATCH; break;       /* errSecHostNameMismatch */
      case -67843: case -25318:                                     /* errSecNotTrusted, errSecCreateChainFailed */
        why = X509_check_issued(leaf, leaf) == X509_V_OK ? X509_V_ERR_DEPTH_ZERO_SELF_SIGNED_CERT : X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY; break;
      default: why = X509_V_ERR_CERT_REJECTED;
    }
  }
  if (e) CFRelease(e);
  if (trust) CFRelease(trust);
  if (policy) CFRelease(policy);
  if (name) CFRelease(name);
  if (certs) CFRelease(certs);
  return why;
}

/* In place of OpenSSL's own check of a server's chain, its name included. */
static int vtls_ask(X509_STORE_CTX *x, void *arg) {
  (void)arg;
  X509 *leaf = X509_STORE_CTX_get0_cert(x);
  X509_VERIFY_PARAM *p = X509_STORE_CTX_get0_param(x);
  const char *host = X509_VERIFY_PARAM_get0_host(p, 0);
  char *ip = host ? NULL : X509_VERIFY_PARAM_get1_ip_asc(p);
  /* every session here has the one or the other (vtls_client) */
  int why = !leaf || (!host && !ip) ? X509_V_ERR_UNSPECIFIED
          : ip && X509_check_ip_asc(leaf, ip, 0) != 1 ? X509_V_ERR_IP_ADDRESS_MISMATCH
          : host && X509_check_host(leaf, host, 0, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS, NULL) != 1 ? X509_V_ERR_HOSTNAME_MISMATCH
          : vtls_asked(leaf, X509_STORE_CTX_get0_untrusted(x), host);
  OPENSSL_free(ip);
  X509_STORE_CTX_set_error(x, why);
  return why == X509_V_OK;
}
#endif
/* Have c, whose store is the default one, ask the system. */
static void vtls_ask_by(SSL_CTX *c) {
#if LIMEN_TLS_ASKS
  if (!getenv("SSL_CERT_FILE") && !getenv("SSL_CERT_DIR")) SSL_CTX_set_cert_verify_callback(c, vtls_ask, NULL);
#else
  (void)c;
#endif
}

static void vtls_client_init(void) {
  SSL_CTX *c = SSL_CTX_new(TLS_client_method());
  if (!c) { vtls_queue_err(vtls_client_err, sizeof vtls_client_err, "cannot set up TLS"); return; }
  vtls_client_common(c);
  if (SSL_CTX_set_default_verify_paths(c) != 1) {
    vtls_queue_err(vtls_client_err, sizeof vtls_client_err, "cannot load the trusted certificates");
    SSL_CTX_free(c);
    return;
  }
  /* The store OpenSSL was built with may not exist on this machine (a
     release binary linked against Homebrew's OpenSSL, run without
     Homebrew, or a static one from another distribution). Then use the system's bundle, unless the environment names
     a store. */
  vtls_ask_by(c);
  if (!LIMEN_TLS_ASKS && !getenv("SSL_CERT_FILE") && !getenv("SSL_CERT_DIR") &&
      access(X509_get_default_cert_file(), R_OK) != 0 &&
      !vtls_hashed_dir(X509_get_default_cert_dir())) {
    static const char *const bundles[] = {
      "/etc/ssl/cert.pem",                      /* macOS, Alpine, BSDs */
      "/etc/ssl/certs/ca-certificates.crt",     /* Debian, Ubuntu */
      "/etc/pki/tls/certs/ca-bundle.crt",       /* Fedora, RHEL */
    };
    for (size_t i = 0; i < sizeof bundles / sizeof *bundles; i++)
      if (access(bundles[i], R_OK) == 0 && SSL_CTX_load_verify_locations(c, bundles[i], NULL) == 1) break;
  }
  /* Work out the trusted certificates' extensions (key ids, usage) now,
     while no other thread can see them. OpenSSL otherwise fills them in on
     first use, under the certificate's lock with a lock-free acquire/release
     check in front. That is correct, but ThreadSanitizer cannot see the
     atomics inside an uninstrumented libcrypto, so two handshakes checking
     their chains against the same CA at once read as a race on the CA's key
     id. Certificates an SSL_CERT_DIR lookup loads later are still filled in
     lazily, which is just as safe. */
  STACK_OF(X509_OBJECT) *objs = X509_STORE_get0_objects(SSL_CTX_get_cert_store(c));
  for (int i = 0; i < sk_X509_OBJECT_num(objs); i++) {
    X509 *x = X509_OBJECT_get0_X509(sk_X509_OBJECT_value(objs, i));
    if (x) (void)X509_check_purpose(x, -1, 0);
  }
  ERR_clear_error();
  vtls_client_ctx = c;
}

/* A client context of a Net's own, in place of the default one: made by
   `trusting` (its own trust store, nothing from the environment),
   `presenting` (a certificate and key to show a server that asks) or
   `offering` (application protocols to offer, ALPN). Each call makes a new
   one from the parts of the one it was called on, so each keeps what the
   others set. Shared by
   reference count between the Nets that hold it and the Conns opened
   through them (for start_tls); a session keeps the SSL_CTX itself (SSL_new
   counts it), so dropping the last holder never pulls it from under a live
   connection. */
typedef struct VTlsClient {
  int64_t rc;      /* holders, counted atomically */
  SSL_CTX *ctx;    /* verifies against `trust`, presents `cert` */
  X509_STORE *trust;   /* the certificates given to `trusting`, else the default context's store (ctx holds it too) */
  X509 *cert;          /* `presenting`: the leaf, or NULL */
  STACK_OF(X509) *chain;   /* its intermediates, or NULL */
  EVP_PKEY *key;       /* its private key, or NULL */
  unsigned char *alpn; /* `offering`: the protocols, in ALPN's wire form (each name after its length byte), or NULL */
  unsigned alpn_len;
} VTlsClient;

static inline VTlsClient *vtls_client_dup(VTlsClient *c) {
  if (c) __atomic_fetch_add(&c->rc, 1, __ATOMIC_RELAXED);
  return c;
}
static void vtls_client_free(VTlsClient *c) {
  X509_STORE_free(c->trust);
  X509_free(c->cert);
  sk_X509_pop_free(c->chain, X509_free);
  EVP_PKEY_free(c->key);
  free(c->alpn);
  SSL_CTX_free(c->ctx);
  free(c);
}
/* 1 when that was the last holder and the context is gone */
static int vtls_client_drop(VTlsClient *c) {
  if (!c || __atomic_sub_fetch(&c->rc, 1, __ATOMIC_ACQ_REL) != 0) return 0;
  vtls_client_free(c);
  return 1;
}

/* PEM files are never encrypted here: no prompt for a passphrase */
static int vtls_no_pass(char *buf, int size, int rw, void *u) { (void)buf; (void)size; (void)rw; (void)u; return 0; }

/* The trust a new context starts from: from's, else the default context's
   store (the system's, as vtls_client_init loads it). NULL with err set
   when the default trust cannot be loaded. */
static X509_STORE *vtls_parent_trust(const VTlsClient *from, char *err, size_t en) {
  if (from) return from->trust;
  pthread_once(&vtls_once, vtls_client_init);
  if (!vtls_client_ctx) { snprintf(err, en, "%s", vtls_client_err); return NULL; }
  return SSL_CTX_get_cert_store(vtls_client_ctx);
}

/* A client context that verifies against trust, when cert is set presents
   cert, chain and key, and when alpn_len is not 0 offers the protocols in
   alpn (wire form). It takes references (and a copy of alpn) of its own.
   NULL with err set on failure. */
static VTlsClient *vtls_client_make(X509_STORE *trust, X509 *cert, STACK_OF(X509) *chain, EVP_PKEY *key,
                                    const unsigned char *alpn, unsigned alpn_len, char *err, size_t en) {
  SSL_CTX *c = SSL_CTX_new(TLS_client_method());
  VTlsClient *v = c ? (VTlsClient *)calloc(1, sizeof *v) : NULL;
  if (!v) { if (c) SSL_CTX_free(c); vtls_queue_err(err, en, "cannot set up TLS"); return NULL; }
  vtls_client_common(c);
  v->rc = 1; v->ctx = c;
  /* the context takes one reference to the store, the VTlsClient the other */
  X509_STORE_up_ref(trust); X509_STORE_up_ref(trust);
  SSL_CTX_set_cert_store(c, trust);
  v->trust = trust;
  /* (a store of `trusting`'s is no one else's to add to) */
  if (vtls_client_ctx && trust == SSL_CTX_get_cert_store(vtls_client_ctx)) vtls_ask_by(c);
  if (alpn_len) {
    v->alpn = (unsigned char *)malloc(alpn_len);
    /* SSL_CTX_set_alpn_protos returns 0 on success */
    if (!v->alpn || SSL_CTX_set_alpn_protos(c, alpn, alpn_len) != 0) { vtls_client_free(v); vtls_queue_err(err, en, "cannot set the protocols to offer"); return NULL; }
    memcpy(v->alpn, alpn, alpn_len);
    v->alpn_len = alpn_len;
  }
  if (cert) {
    X509_up_ref(cert); v->cert = cert;
    EVP_PKEY_up_ref(key); v->key = key;
    if (chain && !(v->chain = X509_chain_up_ref(chain))) { vtls_client_free(v); vtls_queue_err(err, en, "cannot set up TLS"); return NULL; }
    int used = SSL_CTX_use_certificate(c, cert) == 1 && (!chain || SSL_CTX_set1_chain(c, chain) == 1);
    if (!used) { vtls_client_free(v); vtls_queue_err(err, en, "cannot use the certificate"); return NULL; }
    if (SSL_CTX_use_PrivateKey(c, key) != 1 || SSL_CTX_check_private_key(c) != 1) {
      vtls_client_free(v); ERR_clear_error();
      snprintf(err, en, "tls: the private key does not match the certificate");
      return NULL;
    }
  }
  ERR_clear_error();
  return v;
}

/* Reading PEM text block by block: after the last block the read ends with
   "no start line"; any other error is a block that is cut short or does
   not decode. */
static int vtls_pem_bad(void) {
  unsigned long e = ERR_peek_last_error();
  return e && !(ERR_GET_LIB(e) == ERR_LIB_PEM && ERR_GET_REASON(e) == PEM_R_NO_START_LINE);
}

/* `net.trusting(ca)` on a Net whose context is from (NULL: the default): a
   client context that trusts the CERTIFICATE blocks in the PEM text ca and
   nothing else, and presents from's certificate, if any. Other blocks (a
   key, say) are passed over; text with no certificate, or a certificate
   block that does not parse, is an error here rather than at the first
   connection. NULL with err set on failure. */
static VTlsClient *vtls_trusting(const VTlsClient *from, const char *pem, size_t n, char *err, size_t en) {
  ERR_clear_error();
  if (n > INT32_MAX) { snprintf(err, en, "tls: the CA text is too large"); return NULL; }
  X509_STORE *st = X509_STORE_new();
  BIO *b = st ? BIO_new_mem_buf(pem, (int)n) : NULL;
  if (!b) { X509_STORE_free(st); snprintf(err, en, "tls: out of memory"); return NULL; }
  int count = 0, full = 0;
  X509 *x;
  while ((x = PEM_read_bio_X509(b, NULL, vtls_no_pass, NULL)) != NULL) {
    /* fill in the extensions now, as vtls_client_init does for its store */
    (void)X509_check_purpose(x, -1, 0);
    /* since OpenSSL 1.1.1 a certificate already in the store is accepted,
       so this fails only when memory runs out */
    if (X509_STORE_add_cert(st, x) != 1) full = 1;
    X509_free(x);
    count++;
    if (full) break;
  }
  int bad = !full && vtls_pem_bad();
  BIO_free(b);
  ERR_clear_error();
  if (full || bad || count == 0) {
    X509_STORE_free(st);
    snprintf(err, en, full ? "tls: out of memory"
                      : bad ? "tls: a PEM certificate in the CA text does not parse"
                      : "tls: no PEM certificate in the CA text");
    return NULL;
  }
  VTlsClient *v = vtls_client_make(st, from ? from->cert : NULL, from ? from->chain : NULL, from ? from->key : NULL,
                                   from ? from->alpn : NULL, from ? from->alpn_len : 0, err, en);
  X509_STORE_free(st);   /* v holds its own references */
  return v;
}

/* `net.presenting(cert, key)` on a Net whose context is from (NULL: the
   default): a client context with from's trust that presents the
   certificate in cert (the leaf, then any intermediates of its chain) with
   the unencrypted private key in key when a server asks for one. Text with
   no certificate, a certificate block that does not parse, no usable key
   or a key that is not the certificate's is an error here. NULL with err
   set on failure. */
static VTlsClient *vtls_presenting(const VTlsClient *from, const char *cert, size_t cl, const char *key, size_t kl, char *err, size_t en) {
  ERR_clear_error();
  if (cl > INT32_MAX || kl > INT32_MAX) { snprintf(err, en, "tls: the certificate or key is too large"); return NULL; }
  X509_STORE *trust = vtls_parent_trust(from, err, en);
  if (!trust) return NULL;
  BIO *b = BIO_new_mem_buf(cert, (int)cl);
  STACK_OF(X509) *chain = sk_X509_new_null();
  if (!b || !chain) { BIO_free(b); sk_X509_free(chain); snprintf(err, en, "tls: out of memory"); return NULL; }
  X509 *leaf = NULL, *x;
  int full = 0;
  while ((x = PEM_read_bio_X509(b, NULL, vtls_no_pass, NULL)) != NULL) {
    (void)X509_check_purpose(x, -1, 0);
    if (!leaf) leaf = x;
    else if (!sk_X509_push(chain, x)) { X509_free(x); full = 1; break; }
  }
  int bad = !full && vtls_pem_bad();
  BIO_free(b);
  ERR_clear_error();
  const char *why = full ? "tls: out of memory"
                  : bad ? "tls: a PEM certificate in the certificate text does not parse"
                  : !leaf ? "tls: no PEM certificate in the certificate text" : NULL;
  EVP_PKEY *k = NULL;
  if (!why) {
    b = BIO_new_mem_buf(key, (int)kl);
    k = b ? PEM_read_bio_PrivateKey(b, NULL, vtls_no_pass, NULL) : NULL;
    BIO_free(b);
    ERR_clear_error();
    if (!k) why = "tls: no unencrypted PEM private key in the key text";
  }
  VTlsClient *v = NULL;
  if (why) snprintf(err, en, "%s", why);
  else v = vtls_client_make(trust, leaf, sk_X509_num(chain) > 0 ? chain : NULL, k,
                            from ? from->alpn : NULL, from ? from->alpn_len : 0, err, en);
  X509_free(leaf);
  sk_X509_pop_free(chain, X509_free);
  EVP_PKEY_free(k);
  return v;
}

/* `net.offering(protocols)` on a Net whose context is from (NULL: the
   default): a client context with from's trust and certificate that offers
   the protocols in wire (ALPN's wire form, each name after a byte with its
   length; n bytes, none when n is 0). NULL
   with err set on failure. */
static VTlsClient *vtls_offering(const VTlsClient *from, const unsigned char *wire, size_t n, char *err, size_t en) {
  ERR_clear_error();
  X509_STORE *trust = vtls_parent_trust(from, err, en);
  if (!trust) return NULL;
  return vtls_client_make(trust, from ? from->cert : NULL, from ? from->chain : NULL, from ? from->key : NULL, wire, (unsigned)n, err, en);
}

/* ---------- what a session writes ----------
   A large write is many records of 16 KB. OpenSSL hands each to the socket
   by itself, and each such call costs more than encrypting the record. So
   vtls_write has it put them side by side in a buffer of the thread's, and
   sends that in one call. What the socket has no room for is kept with the
   session and goes before anything else. */
#define VTLS_RECORD 16384
#define VTLS_GATHER (8 * (VTLS_RECORD + 1024))

/* 1 once nothing is held, 0 when the socket has no room, -1 with errno. */
static int vtls_unhold(VTls *t) {
  while (t->held_n > 0) {
    ssize_t k = write(t->fd, t->held + t->held_at, t->held_n);
    if (k < 0 && errno == EINTR) continue;
    if (k < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return 0;
    if (k < 0) return -1;
    t->held_at += (size_t)k;
    __atomic_store_n(&t->held_n, t->held_n - (size_t)k, __ATOMIC_RELAXED);
  }
  if (t->held) { free(t->held); t->held = NULL; }
  return 1;
}
static int vtls_out_write(BIO *b, const char *p, int n) {
  VTls *t = (VTls *)BIO_get_data(b);
  BIO_clear_retry_flags(b);
  if (t->gather) {
    if ((size_t)n > VTLS_GATHER - t->gathered) { BIO_set_retry_write(b); return -1; }
    memcpy(t->gather + t->gathered, p, (size_t)n);
    t->gathered += (size_t)n;
    return n;
  }
  int k = vtls_unhold(t);
  if (k > 0) k = (int)write(t->fd, p, (size_t)n);
  else if (k == 0) { errno = EAGAIN; k = -1; }
  if (k < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) BIO_set_retry_write(b);
  return k;
}
static long vtls_out_ctrl(BIO *b, int cmd, long n, void *p) {
  (void)b; (void)n; (void)p;
  return cmd == BIO_CTRL_FLUSH || cmd == BIO_CTRL_DUP;
}
static int vtls_out_create(BIO *b) { BIO_set_init(b, 1); return 1; }
static BIO_METHOD *vtls_out_method;
static pthread_once_t vtls_out_once = PTHREAD_ONCE_INIT;
static void vtls_out_init(void) {
  BIO_METHOD *m = BIO_meth_new(BIO_get_new_index() | BIO_TYPE_SOURCE_SINK, "limen socket");
  if (!m) return;
  BIO_meth_set_write(m, vtls_out_write);
  BIO_meth_set_ctrl(m, vtls_out_ctrl);
  BIO_meth_set_create(m, vtls_out_create);
  vtls_out_method = m;
}

static VTls *vtls_new(SSL_CTX *ctx, int fd, int server, char *err, size_t en) {
  SSL *s = SSL_new(ctx);
  if (!s) { vtls_queue_err(err, en, "cannot start a session"); return NULL; }
  if (SSL_set_fd(s, fd) != 1) { SSL_free(s); vtls_queue_err(err, en, "cannot start a session"); return NULL; }
  VTls *t = (VTls *)calloc(1, sizeof *t);
  if (!t) { SSL_free(s); snprintf(err, en, "tls: out of memory"); return NULL; }
  t->ssl = s; t->server = server; t->fd = fd;
  pthread_once(&vtls_out_once, vtls_out_init);
  t->out = vtls_out_method ? BIO_new(vtls_out_method) : NULL;
  if (t->out) { BIO_set_data(t->out, t); SSL_set0_wbio(s, t->out); }
  pthread_mutex_init(&t->mu, NULL);
  if (server && t->out) { SSL_set_app_data(s, t); SSL_set_msg_callback(s, vtls_seen); }
  if (server) SSL_set_accept_state(s); else SSL_set_connect_state(s);
  return t;
}

/* A client session on connected socket fd that will check the certificate
   against host: a DNS name (also sent as SNI) or an IP address. With a
   VTlsClient (a Net's own), its context; else the default one. offer 0
   leaves out the context's protocols (Net.get speaks HTTP/1.1 only). */
static VTls *vtls_client(const VTlsClient *with, int fd, const char *host, int offer, char *err, size_t en) {
  SSL_CTX *ctx;
  if (with) ctx = with->ctx;
  else {
    pthread_once(&vtls_once, vtls_client_init);
    if (!vtls_client_ctx) { snprintf(err, en, "%s", vtls_client_err); return NULL; }
    ctx = vtls_client_ctx;
  }
  VTls *t = vtls_new(ctx, fd, 0, err, en);
  if (!t) return NULL;
  struct in_addr a4; struct in6_addr a6;
  int ok;
  if (inet_pton(AF_INET, host, &a4) == 1 || inet_pton(AF_INET6, host, &a6) == 1)
    ok = X509_VERIFY_PARAM_set1_ip_asc(SSL_get0_param(t->ssl), host) == 1;
  else {
    SSL_set_hostflags(t->ssl, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS);
    ok = SSL_set_tlsext_host_name(t->ssl, host) == 1 && SSL_set1_host(t->ssl, host) == 1;
  }
  if (!ok) {
    vtls_queue_err(err, en, "cannot set the host to verify");
    SSL_free(t->ssl); pthread_mutex_destroy(&t->mu); free(t);
    return NULL;
  }
  /* an empty list clears what the session took from its context (1.1.1
     reports that as a failure, though it clears it) */
  if (!offer && with && with->alpn_len) { (void)SSL_set_alpn_protos(t->ssl, NULL, 0); ERR_clear_error(); }
  return t;
}

/* The protocol the handshake agreed on (ALPN), copied into out (at most
   256 bytes); its length, 0 when none was. */
static int vtls_protocol(VTls *t, char *out) {
  const unsigned char *p = NULL;
  unsigned n = 0;
  pthread_mutex_lock(&t->mu);
  SSL_get0_alpn_selected(t->ssl, &p, &n);
  if (p && n) memcpy(out, p, n); else n = 0;
  pthread_mutex_unlock(&t->mu);
  return (int)n;
}

/* A server context's protocols (ALPN wire form), kept in the context's ex
   data so they live as long as it does, sessions included. */
typedef struct VTlsAlpn { unsigned len; unsigned char data[]; } VTlsAlpn;
static int vtls_alpn_index = -1;
static pthread_once_t vtls_alpn_once = PTHREAD_ONCE_INIT;
static void vtls_alpn_free(void *parent, void *ptr, CRYPTO_EX_DATA *ad, int idx, long argl, void *argp) {
  (void)parent; (void)ad; (void)idx; (void)argl; (void)argp;
  free(ptr);
}
static void vtls_alpn_init(void) { vtls_alpn_index = SSL_CTX_get_ex_new_index(0, NULL, NULL, NULL, vtls_alpn_free); }

/* The server's choice: the first of its own protocols that the client
   offers; with none in common, no protocol (the handshake goes on). */
static int vtls_alpn_select(SSL *s, const unsigned char **out, unsigned char *outlen, const unsigned char *in, unsigned int inlen, void *arg) {
  (void)s;
  const VTlsAlpn *a = (const VTlsAlpn *)arg;
  for (unsigned i = 0; i < a->len; i += 1u + a->data[i]) {
    unsigned n = a->data[i];
    for (unsigned j = 0; j < inlen; j += 1u + in[j]) {
      unsigned m = in[j];
      if (j + 1 + m > inlen) break;
      if (m == n && memcmp(in + j + 1, a->data + i + 1, n) == 0) { *out = in + j + 1; *outlen = (unsigned char)m; return SSL_TLSEXT_ERR_OK; }
    }
  }
  return SSL_TLSEXT_ERR_NOACK;
}

/* A server context from PEM text: the certificate (then any intermediate
   certificates of its chain) and its private key, agreeing on the first of
   the protocols in alpn (wire form, an bytes; none when an is 0) that a
   client offers. NULL with err set if they cannot be used. */
static SSL_CTX *vtls_server_ctx(const char *cert, size_t cl, const char *key, size_t kl, const unsigned char *alpn, size_t an, char *err, size_t en) {
  ERR_clear_error();
  if (cl > INT32_MAX || kl > INT32_MAX) { snprintf(err, en, "tls: the certificate or key is too large"); return NULL; }
  SSL_CTX *c = SSL_CTX_new(TLS_server_method());
  if (!c) { vtls_queue_err(err, en, "cannot set up TLS"); return NULL; }
  vtls_common(c);
  BIO *b = BIO_new_mem_buf(cert, (int)cl);
  X509 *x = b ? PEM_read_bio_X509(b, NULL, vtls_no_pass, NULL) : NULL;
  if (!x) { BIO_free(b); SSL_CTX_free(c); ERR_clear_error(); snprintf(err, en, "tls: no PEM certificate in the certificate text"); return NULL; }
  if (SSL_CTX_use_certificate(c, x) != 1) { X509_free(x); BIO_free(b); SSL_CTX_free(c); vtls_queue_err(err, en, "cannot use the certificate"); return NULL; }
  X509_free(x);
  while ((x = PEM_read_bio_X509(b, NULL, vtls_no_pass, NULL)) != NULL)
    if (SSL_CTX_add_extra_chain_cert(c, x) != 1) { X509_free(x); break; }   /* takes x on success */
  ERR_clear_error();   /* the end of the text reads as an error */
  BIO_free(b);
  b = BIO_new_mem_buf(key, (int)kl);
  EVP_PKEY *k = b ? PEM_read_bio_PrivateKey(b, NULL, vtls_no_pass, NULL) : NULL;
  BIO_free(b);
  if (!k) { SSL_CTX_free(c); ERR_clear_error(); snprintf(err, en, "tls: no unencrypted PEM private key in the key text"); return NULL; }
  int used = SSL_CTX_use_PrivateKey(c, k);
  EVP_PKEY_free(k);
  if (used != 1 || SSL_CTX_check_private_key(c) != 1) {
    SSL_CTX_free(c); ERR_clear_error();
    snprintf(err, en, "tls: the private key does not match the certificate");
    return NULL;
  }
  /* a record's head and its body in one read. Not for clients: whether a
     connection is still good to use again is seen by what waits in its
     socket (w_conn_idle). */
  SSL_CTX_set_read_ahead(c, 1);
  SSL_CTX_set_keylog_callback(c, vtls_secret);
  if (an) {
    pthread_once(&vtls_alpn_once, vtls_alpn_init);
    VTlsAlpn *a = (VTlsAlpn *)malloc(sizeof *a + an);
    if (!a || vtls_alpn_index < 0 || SSL_CTX_set_ex_data(c, vtls_alpn_index, a) != 1) { free(a); SSL_CTX_free(c); vtls_queue_err(err, en, "cannot set the protocols to offer"); return NULL; }
    a->len = (unsigned)an;
    memcpy(a->data, alpn, an);
    SSL_CTX_set_alpn_select_cb(c, vtls_alpn_select, a);
  }
  return c;
}

/* A listener's certificate can be replaced while it listens. The context it
   began with, which a server's further sockets share, then leads to the one
   that new connections use; a connection keeps the one it was made with. */
typedef struct { pthread_mutex_t mu; SSL_CTX *now; } VTlsNow;
static int vtls_now_index = -1;
static pthread_once_t vtls_now_once = PTHREAD_ONCE_INIT;
static void vtls_now_free(void *parent, void *ptr, CRYPTO_EX_DATA *ad, int idx, long argl, void *argp) {
  (void)parent; (void)ad; (void)idx; (void)argl; (void)argp;
  VTlsNow *w = (VTlsNow *)ptr;
  if (!w) return;
  if (w->now) SSL_CTX_free(w->now);
  pthread_mutex_destroy(&w->mu);
  free(w);
}
static void vtls_now_init(void) { vtls_now_index = SSL_CTX_get_ex_new_index(0, NULL, NULL, NULL, vtls_now_free); }
/* Make the context c of a listener one whose certificate can be replaced */
static int vtls_now_add(SSL_CTX *c) {
  pthread_once(&vtls_now_once, vtls_now_init);
  VTlsNow *w = (VTlsNow *)calloc(1, sizeof *w);
  if (!w) return 0;
  pthread_mutex_init(&w->mu, NULL);
  if (vtls_now_index >= 0 && SSL_CTX_set_ex_data(c, vtls_now_index, w) == 1) return 1;
  pthread_mutex_destroy(&w->mu);
  free(w);
  return 0;
}
/* From now on connections on c's listener use `next`, which is c's to free */
static void vtls_now_set(SSL_CTX *c, SSL_CTX *next) {
  VTlsNow *w = (VTlsNow *)SSL_CTX_get_ex_data(c, vtls_now_index);
  pthread_mutex_lock(&w->mu);
  SSL_CTX *old = w->now;
  w->now = next;
  pthread_mutex_unlock(&w->mu);
  if (old) SSL_CTX_free(old);
}
/* The context for a new connection, for the caller to free */
static SSL_CTX *vtls_now(SSL_CTX *c) {
  VTlsNow *w = (VTlsNow *)SSL_CTX_get_ex_data(c, vtls_now_index);
  pthread_mutex_lock(&w->mu);
  SSL_CTX *n = w->now ? w->now : c;
  SSL_CTX_up_ref(n);
  pthread_mutex_unlock(&w->mu);
  return n;
}

/* The contexts of a listener's other certificates, kept with its first one,
   whose sessions go to the one made for the name the client asks for. */
typedef struct { int n; SSL_CTX *c[]; } VTlsNames;
static int vtls_names_index = -1;
static pthread_once_t vtls_names_once = PTHREAD_ONCE_INIT;
static void vtls_names_drop(VTlsNames *s) {
  if (!s) return;
  for (int i = 0; i < s->n; i++) SSL_CTX_free(s->c[i]);
  free(s);
}
static void vtls_names_free(void *parent, void *ptr, CRYPTO_EX_DATA *ad, int idx, long argl, void *argp) {
  (void)parent; (void)ad; (void)idx; (void)argl; (void)argp;
  vtls_names_drop((VTlsNames *)ptr);
}
static void vtls_names_init(void) { vtls_names_index = SSL_CTX_get_ex_new_index(0, NULL, NULL, NULL, vtls_names_free); }
static int vtls_names_has(SSL_CTX *c, const char *name) {
  X509 *x = SSL_CTX_get0_certificate(c);
  return x && X509_check_host(x, name, 0, 0, NULL) == 1;
}
static int vtls_names_pick(SSL *s, int *alert, void *arg) {
  (void)alert;
  SSL_CTX *first = (SSL_CTX *)arg;
  const char *name = SSL_get_servername(s, TLSEXT_NAMETYPE_host_name);
  if (!name || vtls_names_has(first, name)) return SSL_TLSEXT_ERR_OK;
  VTlsNames *l = (VTlsNames *)SSL_CTX_get_ex_data(first, vtls_names_index);
  for (int i = 0; l && i < l->n; i++)
    if (vtls_names_has(l->c[i], name)) { SSL_set_SSL_CTX(s, l->c[i]); break; }
  ERR_clear_error();
  return SSL_TLSEXT_ERR_OK;
}
/* Give the context c the others, which are its to free from then on */
static int vtls_names_add(SSL_CTX *c, VTlsNames *others) {
  pthread_once(&vtls_names_once, vtls_names_init);
  if (vtls_names_index < 0 || SSL_CTX_set_ex_data(c, vtls_names_index, others) != 1) { vtls_names_drop(others); return 0; }
  SSL_CTX_set_tlsext_servername_callback(c, vtls_names_pick);
  SSL_CTX_set_tlsext_servername_arg(c, c);
  return 1;
}

/* Why this thread's last vtls_step failed, as an errno: ECONNRESET when the
   other side is gone, 0 for what only the message tells. */
static __thread int vtls_errno;
__attribute__((noinline)) static int vtls_why(void) { return vtls_errno; }
/* `errno` as a message, and for vtls_why. */
static void vtls_sys_err(char *err, size_t en) {
  vtls_errno = errno;
  snprintf(err, en, "tls: %s", strerror(vtls_errno));
}

static void vtls_fail(VTls *t, int e, char *err, size_t en) {
  if (e == SSL_ERROR_SSL && !t->server) {
    long v = SSL_get_verify_result(t->ssl);
    if (v != X509_V_OK) {
      snprintf(err, en, "tls: certificate verify failed: %s", X509_verify_cert_error_string(v));
      ERR_clear_error();
      return;
    }
  }
  if (e == SSL_ERROR_SSL) { vtls_queue_err(err, en, "handshake or record error"); return; }
  if (e == SSL_ERROR_SYSCALL) {
    if (errno != 0) vtls_sys_err(err, en);
    else { snprintf(err, en, "tls: the connection was closed during the handshake"); vtls_errno = ECONNRESET; }
    ERR_clear_error();
    return;
  }
  snprintf(err, en, "tls: error %d", e);
  ERR_clear_error();
}

/* The peer closed the socket without a close message (OpenSSL 3 reports
   it as an error; 1.1.1 as a system error with no errno). */
static int vtls_is_cut(int e) {
#ifdef SSL_R_UNEXPECTED_EOF_WHILE_READING
  if (e == SSL_ERROR_SSL && ERR_GET_REASON(ERR_peek_last_error()) == SSL_R_UNEXPECTED_EOF_WHILE_READING) return 1;
#endif
  return e == SSL_ERROR_SYSCALL && errno == 0 && ERR_peek_last_error() == 0;
}

/* The socket calls, which cost less than read and write (w_conn_step). */
static ssize_t vtls_recv(int fd, char *p, size_t n) {
#if defined(__linux__) && !defined(__SANITIZE_THREAD__)
  return syscall(SYS_recvfrom, fd, p, n, 0, NULL, NULL);
#else
  return read(fd, p, n);
#endif
}
static ssize_t vtls_put(int fd, const char *p, size_t n) {
#if defined(__linux__) && !defined(__SANITIZE_THREAD__)
  return syscall(SYS_sendto, fd, p, n, MSG_NOSIGNAL, NULL, 0);
#else
  return write(fd, p, n);
#endif
}
/* A thread's own room for records, or NULL. */
static char *vtls_room(void) {
  static __thread char *room;
  if (!room) room = (char *)malloc(VTLS_GATHER);
  return room;
}
/* Sends the n bytes at p. What the socket has no room for is held. 0 with
   errno when they cannot go. */
static int vtls_send(VTls *t, const char *p, size_t n) {
  while (n > 0 && t->held_n == 0) {
    ssize_t k = vtls_put(t->fd, p, n);
    if (k < 0 && errno == EINTR) continue;
    if (k < 0 && errno != EAGAIN && errno != EWOULDBLOCK) return 0;
    if (k < 0) break;
    p += k; n -= (size_t)k;
  }
  if (n == 0) return 1;
  char *all = (char *)malloc(t->held_n + n);
  if (!all) { errno = ENOMEM; return 0; }
  if (t->held_n > 0) memcpy(all, t->held + t->held_at, t->held_n);
  memcpy(all + t->held_n, p, n);
  free(t->held);
  t->held = all; t->held_at = 0;
  __atomic_store_n(&t->held_n, t->held_n + n, __ATOMIC_RELAXED);
  return 1;
}

/* SSL_write, of several records when there are that many bytes. */
static int vtls_write(VTls *t, const char *p, int n) {
  char *room;
  if (n <= VTLS_RECORD || !SSL_is_init_finished(t->ssl) || SSL_get_wbio(t->ssl) != t->out || !(room = vtls_room())) return SSL_write(t->ssl, p, n);
  int done = 0, r = 1;
  t->gather = room; t->gathered = 0;
  while (done < n && VTLS_GATHER - t->gathered >= VTLS_RECORD + 1024) {
    r = SSL_write(t->ssl, p + done, n - done < VTLS_RECORD ? n - done : VTLS_RECORD);
    if (r <= 0) break;
    done += r;
  }
  t->gather = NULL;
  if (!vtls_send(t, room, t->gathered)) return VTLS_SENT_NONE;
  return done > 0 ? done : r;
}

/* ---------- a server's records, without OpenSSL's record layer ----------
   OpenSSL spends more on what is around a small record than on encrypting
   it. So once it has done a TLS 1.3 handshake, and has nothing of the
   connection's in its hands, a server's session goes on here: its ciphers
   are still OpenSSL's, set up with the keys of the traffic secrets that the
   handshake gave (RFC 8446, 5 and 7.3). Everything else stays with OpenSSL:
   TLS 1.2, a client that asked for small records, and a session that has
   changed its keys before this. */
typedef struct VTlsOwn {
  int on, not;                    /* the records are done here; they never will be */
  int have;                       /* which secrets are known: 1 the client's, 2 ours */
  int sha384;
  size_t sn;                      /* a secret's length */
  unsigned char secret[2][48], iv[2][12];   /* the client's, ours */
  uint64_t seq[2];                /* the next record's number */
  EVP_CIPHER_CTX *aead[2];
  char *in;                       /* what was read and not given yet: */
  size_t text_at, text_n;         /*   opened */
  size_t rec_at, rec_n;           /*   records, the last one maybe a part */
  unsigned char part[5];          /* of a key update */
  size_t part_n;
  int owed;                       /* the client asked for a change of our keys */
  int all;                        /* the last read took all that the socket had */
  int ended, bad;                 /* the client's close message came; nothing more can be read */
} VTlsOwn;
#define VTLS_IN (5 + VTLS_RECORD + 256)   /* the longest record */

static int vquic_label(int sha384, const unsigned char *secret, size_t sn, const char *label, unsigned char *out, size_t n);

/* The secret in a line of the key log, if it is the one called `name` (with
   a space at its end): 1, 0 when it is another, -1 when it makes no sense. */
static int vtls_logged(const char *line, const char *name, unsigned char secret[EVP_MAX_MD_SIZE], size_t *n) {
  size_t k = strlen(name);
  if (strncmp(line, name, k) != 0) return 0;
  const char *hex = strchr(line + k, ' ');   /* after the client's random */
  *n = 0;
  if (!hex) return -1;
  for (hex++; hex[0] && hex[1] && *n < EVP_MAX_MD_SIZE; hex += 2) {
    unsigned v;
    if (sscanf(hex, "%2x", &v) != 1) return -1;
    secret[(*n)++] = (unsigned char)v;
  }
  return *n > 0 ? 1 : -1;
}
#ifdef VQUIC_HOOKS
static void vquic_secret(const SSL *s, const char *line);
#endif
/* The key log of a server's contexts. OpenSSL tells a secret as it starts to
   use it, so the records that vtls_seen counts from here on are those
   protected with it. */
static void vtls_secret(const SSL *s, const char *line) {
#ifdef VQUIC_HOOKS
  vquic_secret(s, line);
#endif
  VTls *t = (VTls *)SSL_get_app_data(s);
  if (!t) return;
  static const char *const names[2] = { "CLIENT_TRAFFIC_SECRET_0 ", "SERVER_TRAFFIC_SECRET_0 " };
  for (int i = 0; i < 2; i++) {
    unsigned char secret[EVP_MAX_MD_SIZE];
    size_t n = 0;
    int is = vtls_logged(line, names[i], secret, &n);
    if (is == 0) continue;
    if (!t->own) t->own = (VTlsOwn *)calloc(1, sizeof *t->own);
    if (t->own) {
      VTlsOwn *o = t->own;
      if (is < 0 || n > sizeof o->secret[i] || (o->sn && o->sn != n)) o->not = 1;
      else { memcpy(o->secret[i], secret, n); o->sn = n; o->have |= 1 << i; o->seq[i] = 0; }
    }
    OPENSSL_cleanse(secret, sizeof secret);
  }
}
/* What OpenSSL reads and writes before that: the records are counted, and
   anything but the program's text leaves the session with it. */
static void vtls_seen(int write, int version, int type, const void *buf, size_t n, SSL *s, void *arg) {
  (void)version; (void)arg;
  VTls *t = (VTls *)SSL_get_app_data(s);
  VTlsOwn *o = t ? t->own : NULL;
  const unsigned char *p = (const unsigned char *)buf;
  if (!o || n == 0) return;
  if (type == SSL3_RT_HEADER && p[0] == SSL3_RT_APPLICATION_DATA) o->seq[write != 0]++;
  /* a message of the handshake's kind after it, or a part of one */
  if ((type == SSL3_RT_HANDSHAKE && p[0] == SSL3_MT_KEY_UPDATE) || (type == SSL3_RT_INNER_CONTENT_TYPE && !write && (o->have & 1) && p[0] != SSL3_RT_APPLICATION_DATA)) o->not = 1;
}
static void vtls_own_free(VTlsOwn *o) {
  if (!o) return;
  for (int i = 0; i < 2; i++) EVP_CIPHER_CTX_free(o->aead[i]);
  free(o->in);
  OPENSSL_cleanse(o, sizeof *o);
  free(o);
}
/* The keys of direction i's secret, set up. */
static int vtls_own_keys(VTlsOwn *o, int i) {
  unsigned char key[EVP_MAX_KEY_LENGTH];
  size_t kn = (size_t)EVP_CIPHER_CTX_key_length(o->aead[i]);
  int ok = vquic_label(o->sha384, o->secret[i], o->sn, "key", key, kn) && vquic_label(o->sha384, o->secret[i], o->sn, "iv", o->iv[i], 12) &&
           EVP_CipherInit_ex(o->aead[i], NULL, NULL, key, NULL, i) == 1;
  OPENSSL_cleanse(key, sizeof key);
  return ok;
}
/* The next secret of direction i, for a key update (RFC 8446, 7.2). */
static int vtls_own_next(VTlsOwn *o, int i) {
  unsigned char next[48];
  int ok = vquic_label(o->sha384, o->secret[i], o->sn, "traffic upd", next, o->sn);
  if (ok) memcpy(o->secret[i], next, o->sn);
  OPENSSL_cleanse(next, sizeof next);
  o->seq[i] = 0;
  return ok && vtls_own_keys(o, i);
}
/* Whether the records of t are done here, from now on if they can be. */
static int vtls_owns(VTls *t) {
  VTlsOwn *o = t->own;
  if (!o || o->not) return 0;
  if (o->on) return 1;
  /* between two records, with none read ahead */
  if (o->have != 3 || t->stuck || !SSL_is_init_finished(t->ssl) || SSL_has_pending(t->ssl) || strcmp(SSL_rstate_string(t->ssl), "RH") != 0) return 0;
  const SSL_CIPHER *c = SSL_get_current_cipher(t->ssl);
  unsigned id = c ? SSL_CIPHER_get_protocol_id(c) : 0;
  const EVP_CIPHER *e = id == 0x1301 ? EVP_aes_128_gcm() : id == 0x1302 ? EVP_aes_256_gcm() : id == 0x1303 ? EVP_chacha20_poly1305() : NULL;
  SSL_SESSION *ss = SSL_get_session(t->ssl);
  o->sha384 = id == 0x1302;
  int ok = e && SSL_version(t->ssl) == TLS1_3_VERSION && o->sn == (o->sha384 ? 48 : 32) && SSL_get_shutdown(t->ssl) == 0 &&
           SSL_get_wbio(t->ssl) == t->out && ss && SSL_SESSION_get_max_fragment_length(ss) == 0;
  for (int i = 0; ok && i < 2; i++)
    ok = (o->aead[i] = EVP_CIPHER_CTX_new()) != NULL && EVP_CipherInit_ex(o->aead[i], e, NULL, NULL, NULL, i) == 1 && vtls_own_keys(o, i);
  if (!ok) { ERR_clear_error(); o->not = 1; return 0; }
  SSL_set_msg_callback(t->ssl, NULL);
  (void)SSL_free_buffers(t->ssl);
  return o->on = 1;
}
/* Starts the cipher for the next record of direction i, whose header is h. */
static int vtls_own_start(VTlsOwn *o, int i, const unsigned char *h) {
  unsigned char iv[12];
  int len = 0;
  uint64_t seq = o->seq[i]++;
  memcpy(iv, o->iv[i], 12);
  for (int k = 0; k < 8; k++) iv[11 - k] ^= (unsigned char)(seq >> (8 * k));
  return EVP_CipherInit_ex(o->aead[i], NULL, NULL, NULL, iv, -1) == 1 && EVP_CipherUpdate(o->aead[i], NULL, &len, h, 5) == 1;
}
/* Writes to `to` the record of the n bytes at p, a message of `type`: its
   length, 0 when that fails. */
static size_t vtls_seal(VTlsOwn *o, unsigned char type, const char *p, size_t n, char *to) {
  unsigned char *h = (unsigned char *)to, *b = h + 5;
  size_t whole = n + 17;
  int len = 0;
  h[0] = SSL3_RT_APPLICATION_DATA; h[1] = 3; h[2] = 3; h[3] = (unsigned char)(whole >> 8); h[4] = (unsigned char)whole;
  if (!vtls_own_start(o, 1, h) || (n && EVP_CipherUpdate(o->aead[1], b, &len, (const unsigned char *)p, (int)n) != 1) ||
      EVP_CipherUpdate(o->aead[1], b + n, &len, &type, 1) != 1 || EVP_CipherFinal_ex(o->aead[1], b + n + 1, &len) != 1 ||
      EVP_CIPHER_CTX_ctrl(o->aead[1], EVP_CTRL_AEAD_GET_TAG, 16, b + n + 1) != 1) return 0;
  return whole + 5;
}
/* A short message of `type`, not a part of what the program writes. */
static int vtls_own_say(VTls *t, unsigned char type, const unsigned char *p, size_t n) {
  char rec[64];
  size_t k = n <= 16 ? vtls_seal(t->own, type, (const char *)p, n, rec) : 0;
  return k > 0 && vtls_send(t, rec, k);
}
/* Changes our keys, if the client has asked for it. */
static int vtls_own_pay(VTls *t) {
  static const unsigned char ours[5] = { SSL3_MT_KEY_UPDATE, 0, 0, 1, 0 };
  if (!t->own->owed) return 1;
  t->own->owed = 0;
  return vtls_own_say(t, SSL3_RT_HANDSHAKE, ours, 5) && vtls_own_next(t->own, 1);
}
/* n bytes at p, or as many as fit one call: how many were taken, or
   VTLS_ERROR. */
static int vtls_own_write(VTls *t, const char *p, int n, char *err, size_t en) {
  char *room = vtls_room();
  size_t full = 0;
  int done = 0;
  if (!room || t->own->bad) { snprintf(err, en, room ? "tls: the connection has failed" : "tls: out of memory"); return VTLS_ERROR; }
  if (!vtls_own_pay(t)) { snprintf(err, en, "tls: cannot change keys"); return VTLS_ERROR; }
  while (done < n && VTLS_GATHER - full >= VTLS_RECORD + 1024) {
    int k = n - done < VTLS_RECORD ? n - done : VTLS_RECORD;
    size_t rec = vtls_seal(t->own, SSL3_RT_APPLICATION_DATA, p + done, (size_t)k, room + full);
    if (rec == 0) { vtls_queue_err(err, en, "cannot encrypt"); return VTLS_ERROR; }
    full += rec; done += k;
  }
  if (!vtls_send(t, room, full)) { vtls_sys_err(err, en); return VTLS_ERROR; }
  return done;
}
/* The end of a session whose client sent what it must not: it is told, and
   so is the program. */
static int vtls_own_bad(VTls *t, int alert, const char *what, char *err, size_t en) {
  unsigned char a[2] = { SSL3_AL_FATAL, (unsigned char)alert };
  if (alert >= 0) (void)vtls_own_say(t, SSL3_RT_ALERT, a, 2);
  ERR_clear_error();
  snprintf(err, en, "tls: %s", what);
  t->own->bad = 1;
  return VTLS_ERROR;
}
/* Opens the record at r in place, n bytes of it after its header: 0 when it
   is no text of the program's, n of it otherwise, or VTLS_ERROR. */
static int vtls_own_open(VTls *t, unsigned char *r, size_t n, char *err, size_t en) {
  VTlsOwn *o = t->own;
  unsigned char *p = r + 5;
  int len = 0;
  size_t k = n - 16;
  if (!vtls_own_start(o, 0, r) || EVP_CipherUpdate(o->aead[0], p, &len, p, (int)k) != 1 ||
      EVP_CIPHER_CTX_ctrl(o->aead[0], EVP_CTRL_AEAD_SET_TAG, 16, p + k) != 1 || EVP_CipherFinal_ex(o->aead[0], p + k, &len) != 1)
    return vtls_own_bad(t, SSL_AD_BAD_RECORD_MAC, "decryption failed or bad record mac", err, en);
  if (k > VTLS_RECORD + 1) return vtls_own_bad(t, SSL_AD_RECORD_OVERFLOW, "a record too long", err, en);
  while (k > 0 && p[k - 1] == 0) k--;   /* padding */
  if (k == 0) return vtls_own_bad(t, SSL_AD_UNEXPECTED_MESSAGE, "a record of no type", err, en);
  int type = p[--k];
  if (o->part_n && type != SSL3_RT_HANDSHAKE) return vtls_own_bad(t, SSL_AD_UNEXPECTED_MESSAGE, "an unexpected message", err, en);
  if (type == SSL3_RT_APPLICATION_DATA) return (int)k;
  if (type == SSL3_RT_ALERT && k == 2) {
    if (p[1] == SSL_AD_CLOSE_NOTIFY) { o->ended = 1; return 0; }
    if (p[1] == SSL_AD_USER_CANCELLED) return 0;
    char what[120];
    snprintf(what, sizeof what, "the peer ended the connection: %s", SSL_alert_desc_string_long(p[1]));
    return vtls_own_bad(t, -1, what, err, en);
  }
  if (type != SSL3_RT_HANDSHAKE || k == 0 || k > sizeof o->part - o->part_n) return vtls_own_bad(t, SSL_AD_UNEXPECTED_MESSAGE, "an unexpected message", err, en);
  /* a key update, which may come in parts and ends its record */
  memcpy(o->part + o->part_n, p, k);
  o->part_n += k;
  const unsigned char *m = o->part;
  if (m[0] != SSL3_MT_KEY_UPDATE) return vtls_own_bad(t, SSL_AD_UNEXPECTED_MESSAGE, "an unexpected message", err, en);
  if (o->part_n >= 4 && (m[1] != 0 || m[2] != 0 || m[3] != 1)) return vtls_own_bad(t, SSL_AD_DECODE_ERROR, "a key update of the wrong length", err, en);
  if (o->part_n < 5) return 0;
  if (m[4] > 1) return vtls_own_bad(t, SSL_AD_ILLEGAL_PARAMETER, "a key update that makes no sense", err, en);
  o->part_n = 0;
  if (!vtls_own_next(o, 0)) return vtls_own_bad(t, SSL_AD_INTERNAL_ERROR, "cannot change keys", err, en);
  /* one answer, before the next text, does for all that came while the
     socket takes nothing */
  if (m[4]) o->owed = 1;
  if (t->held_n == 0 && !vtls_own_pay(t)) return vtls_own_bad(t, -1, "cannot change keys", err, en);
  return 0;
}
/* As vtls_step, for VTLS_READ. */
static int vtls_own_read(VTls *t, char *buf, int n, char *err, size_t en) {
  static __thread char *room;
  VTlsOwn *o = t->own;
  if (n <= 0) return 0;
  if (!o->in && !room && !(room = (char *)malloc(VTLS_IN))) { snprintf(err, en, "tls: out of memory"); return VTLS_ERROR; }
  char *in = o->in ? o->in : room;   /* a session's own only while it has something to keep */
  int got = 0, res = 0, none = 0;
  for (;;) {
    if (o->text_n > 0) {
      size_t k = o->text_n < (size_t)(n - got) ? o->text_n : (size_t)(n - got);
      memcpy(buf + got, in + o->text_at, k);
      o->text_at += k; o->text_n -= k; got += (int)k;
    }
    if (got == n || o->ended) break;
    if (o->bad) { if (!got) { snprintf(err, en, "tls: the connection has failed"); res = VTLS_ERROR; } break; }
    const unsigned char *r = (const unsigned char *)in + o->rec_at;
    if (o->rec_n >= 5) {
      size_t body = (size_t)r[3] << 8 | r[4];
      const char *no = r[0] != SSL3_RT_APPLICATION_DATA || r[1] != 3 ? "an unexpected message" : body < 17 ? "a record too short" : body > VTLS_IN - 5 ? "a record too long" : NULL;
      if (no) { if (!got) res = vtls_own_bad(t, body > VTLS_IN - 5 ? SSL_AD_RECORD_OVERFLOW : SSL_AD_UNEXPECTED_MESSAGE, no, err, en); break; }
      if (o->rec_n >= body + 5) {
        int k = vtls_own_open(t, (unsigned char *)in + o->rec_at, body, err, en);
        if (k > 0) { o->text_at = o->rec_at + 5; o->text_n = (size_t)k; }
        o->rec_at += body + 5; o->rec_n -= body + 5;
        if (k == 0 && ++none > 32) k = vtls_own_bad(t, SSL_AD_UNEXPECTED_MESSAGE, "too many empty records", err, en);
        if (k < 0) { if (!got) res = VTLS_ERROR; break; }
        continue;
      }
    }
    if (got) break;
    if (o->rec_n && o->rec_at) memmove(in, in + o->rec_at, o->rec_n);
    o->rec_at = 0;
    ssize_t k;
    do k = vtls_recv(t->fd, in + o->rec_n, VTLS_IN - o->rec_n); while (k < 0 && errno == EINTR);
    if (k > 0) {
      o->all = (size_t)k < VTLS_IN - o->rec_n;
      o->rec_n += (size_t)k;
    } else {
      if (k < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) res = VTLS_WANT_READ;
      else {
        if (k < 0) vtls_sys_err(err, en); else { snprintf(err, en, "%s", VTLS_CUT_MSG); vtls_errno = ECONNRESET; }
        res = VTLS_ERROR;
      }
      break;
    }
  }
  if (o->text_n + o->rec_n == 0) {
    if (o->in) { free(o->in); o->in = NULL; }
  } else if (!o->in) {
    size_t from = o->text_n ? o->text_at : o->rec_at, k = o->rec_at + o->rec_n - from;
    if (!o->rec_n) k = o->text_n;
    if (!(o->in = (char *)malloc(VTLS_IN))) { snprintf(err, en, "tls: out of memory"); o->bad = 1; o->text_n = o->rec_n = 0; return VTLS_ERROR; }
    memcpy(o->in, room + from, k);
    if (o->text_n) o->text_at -= from;
    o->rec_at -= o->rec_n ? from : o->rec_at;
  }
  return got ? got : res;
}
/* Whether bytes of a write that vtls_step has taken are still to go: a
   write of none goes on with them. */
static int vtls_holds(VTls *t) { return __atomic_load_n(&t->held_n, __ATOMIC_RELAXED) > 0; }

/* Whether what a read has just given was all there is, here and in the
   socket. Only its reader asks. */
static int vtls_drained(VTls *t) {
  pthread_mutex_lock(&t->mu);
  VTlsOwn *o = t->own;
  int is = o && o->on && o->all && o->text_n + o->rec_n == 0 && !o->ended && !o->bad;
  pthread_mutex_unlock(&t->mu);
  return is;
}

/* One non-blocking step. VTLS_READ returns the bytes read, 0 at the end of
   the stream; VTLS_WRITE the bytes written (at least 1); VTLS_HANDSHAKE 0
   once the handshake is done. Otherwise VTLS_WANT_READ / VTLS_WANT_WRITE
   (wait for the socket, then repeat the same call) or VTLS_ERROR with a
   message in err. Never inlined: a caller that waits between steps may go on
   on another thread, while the address of errno or vtls_errno that the
   compiler kept from the step before is the old thread's. */
__attribute__((noinline)) static int vtls_step(VTls *t, int op, void *buf, int n, char *err, size_t en) {
  pthread_mutex_lock(&t->mu);
  int own = op != VTLS_HANDSHAKE && vtls_owns(t);
  if (!own) ERR_clear_error();
  errno = 0;
  vtls_errno = 0;
  int res, r;
  if (op == VTLS_WRITE && (t->held_n > 0 || n == 0)) {
    r = vtls_unhold(t);
    if (r <= 0 || n == 0) {
      if (r < 0) vtls_sys_err(err, en);
      pthread_mutex_unlock(&t->mu);
      return r < 0 ? VTLS_ERROR : r == 0 ? VTLS_WANT_WRITE : 0;
    }
  }
  if (own) {
    r = op == VTLS_READ ? vtls_own_read(t, (char *)buf, n, err, en) : vtls_own_write(t, (const char *)buf, n, err, en);
    pthread_mutex_unlock(&t->mu);
    return r;
  }
  r = op == VTLS_READ ? SSL_read(t->ssl, buf, n) : op == VTLS_WRITE ? vtls_write(t, (const char *)buf, n) : SSL_do_handshake(t->ssl);
  if (r > 0) { res = op == VTLS_HANDSHAKE ? 0 : r; if (op == VTLS_WRITE) t->stuck = 0; }
  else if (r == VTLS_SENT_NONE) { vtls_sys_err(err, en); res = VTLS_ERROR; }
  else {
    int e = SSL_get_error(t->ssl, r);
    if (op == VTLS_WRITE || e == SSL_ERROR_WANT_WRITE) t->stuck = e == SSL_ERROR_WANT_WRITE;
    if (e == SSL_ERROR_WANT_READ) res = VTLS_WANT_READ;
    else if (e == SSL_ERROR_WANT_WRITE) res = VTLS_WANT_WRITE;
    else if (e == SSL_ERROR_ZERO_RETURN && op == VTLS_READ) res = 0;
    else if (vtls_is_cut(e)) {
      snprintf(err, en, "%s", op == VTLS_HANDSHAKE ? "tls: the connection was closed during the handshake" : VTLS_CUT_MSG);
      vtls_errno = ECONNRESET;
      ERR_clear_error();
      res = VTLS_ERROR;
    }
    else if (e == SSL_ERROR_ZERO_RETURN) {
      snprintf(err, en, op == VTLS_HANDSHAKE ? "tls: the connection was closed during the handshake" : "tls: the peer closed the connection");
      vtls_errno = ECONNRESET;
      res = VTLS_ERROR;
    }
    else { vtls_fail(t, e, err, en); res = VTLS_ERROR; }
  }
  pthread_mutex_unlock(&t->mu);
  return res;
}

/* Tell the peer we are done (close_notify), without waiting for its reply. */
static void vtls_close_notify(VTls *t) {
  pthread_mutex_lock(&t->mu);
  if (vtls_owns(t)) {
    static const unsigned char bye[2] = { SSL3_AL_WARNING, SSL_AD_CLOSE_NOTIFY };
    if (!t->own->bad && vtls_unhold(t) > 0) (void)vtls_own_say(t, SSL3_RT_ALERT, bye, 2);
    SSL_set_shutdown(t->ssl, SSL_SENT_SHUTDOWN);   /* its session is good to resume */
  } else if (SSL_is_init_finished(t->ssl)) { ERR_clear_error(); SSL_shutdown(t->ssl); }
  ERR_clear_error();
  pthread_mutex_unlock(&t->mu);
}

static void vtls_free(VTls *t) {
  if (!t) return;
  SSL_free(t->ssl);
  vtls_own_free(t->own);
  pthread_mutex_destroy(&t->mu);
  free(t->held);
  free(t);
}

/* ---------- cryptography beyond TLS: the crypto module ----------

   One entry point for the std module's runtime helper limen_crypto, so
   both backends run the same code. op 1 seals with ChaCha20-Poly1305 (a:
   the 32-byte key, b: the 12-byte nonce, c: associated data, d: the
   plaintext; out: ciphertext then the 16-byte tag), 2 opens (d:
   ciphertext then tag), 3 gives the Ed25519 public key of a 32-byte seed
   (a), 4 signs d with the seed a, 5 verifies the signature c of d against
   the public key a (out: one byte, 1 or 0), 6 gives the X25519 public key
   of the private key a, 7 agrees a shared secret from the private key a
   and the peer's public key b (refusing the all-zero result of a
   low-order point). QUIC's (RFC 9001) are 8, seal with AES-GCM, and 9,
   open (as 1 and 2, with a 16 or 32-byte key), 10, the 5-byte mask that
   hides a packet's number (a: the key, b: the 16-byte sample, c: one byte,
   0 for AES and 1 for ChaCha20), and 11, HKDF-Expand (a: the secret, b:
   the info, c: the length wanted, then 0 for SHA-256 or 1 for SHA-384). 12
   is scrypt (RFC 7914; a: the password, b: the salt, c: one byte each for
   the log2 of N, r, p and the length wanted), slow on purpose, which w_crypto runs
   on the blocking-call pool. For P-256, 13 gives the public point (65 bytes)
   of a private key (a: 32 bytes) and 14 an ECDSA signature in DER, with
   SHA-256 (a: the private key, d: the message). JSON Web Tokens (RFC 7518)
   have 15, which verifies the signature c of d against a public key (a: a
   DER SubjectPublicKeyInfo; out: one byte, 1 or 0), 16, the
   SubjectPublicKeyInfo of a private key (a: PEM), and 17, a signature of d
   (a: the private key in PEM). For all three b is a byte for the kind, 0
   RSA with PKCS #1 v1.5, 1 RSA with PSS, 2 ECDSA and 3 Ed25519, and one for
   the hash, 1 SHA-256, 2 SHA-384 and 3 SHA-512 (0 for Ed25519). An ECDSA
   signature is its two numbers side by side, as those tokens have it.
   0 and *out (malloc'd) on success, -1 and err on failure. */
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/rsa.h>
#include <openssl/ecdsa.h>

/* ---------- the signatures of JSON Web Tokens ---------- */

static const EVP_MD *vjwt_hash(int h) { return h == 1 ? EVP_sha256() : h == 2 ? EVP_sha384() : h == 3 ? EVP_sha512() : NULL; }

/* Reading a key costs more than using it, up to twenty times as much to sign
   with ECDSA, and a server has the same few for every request: so each
   thread keeps those it used last, by the text or DER they were read from. */
typedef struct { int private, last; size_t n; unsigned char *from; EVP_PKEY *k; } VJKey;
enum { VJ_SLOTS = 8 };
static __thread VJKey *vjwt_tls;
static pthread_key_t vjwt_key;
static pthread_once_t vjwt_once = PTHREAD_ONCE_INIT;
static void vjwt_clear(VJKey *s) {
  EVP_PKEY_free(s->k);
  if (s->from) OPENSSL_cleanse(s->from, s->n);
  free(s->from);
  memset(s, 0, sizeof *s);
}
static void vjwt_free(void *p) {
  for (int i = 0; i < VJ_SLOTS; i++) vjwt_clear((VJKey *)p + i);
  free(p);
}
static void vjwt_init(void) { pthread_key_create(&vjwt_key, vjwt_free); }

static EVP_PKEY *vjwt_read(int private, const unsigned char *a, size_t an) {
  if (!private) return d2i_PUBKEY(NULL, &a, (long)an);
  BIO *t = BIO_new_mem_buf(a, (int)an);
  EVP_PKEY *k = t ? PEM_read_bio_PrivateKey(t, NULL, vtls_no_pass, NULL) : NULL;
  BIO_free(t);
  return k;
}

/* The key in a: for the caller to use and not to free. NULL when there is
   none. */
static EVP_PKEY *vjwt_get(int private, const unsigned char *a, size_t an) {
  VJKey *t = vjwt_tls, *old;
  if (!t) {
    pthread_once(&vjwt_once, vjwt_init);
    t = (VJKey *)calloc(VJ_SLOTS, sizeof *t);
    if (!t) return NULL;
    pthread_setspecific(vjwt_key, t);
    vjwt_tls = t;
  }
  old = t;
  for (int i = 0; i < VJ_SLOTS; i++) {
    if (t[i].last < INT_MAX) t[i].last++;   /* how long ago it was used */
    if (t[i].last > old->last) old = &t[i];
  }
  for (int i = 0; i < VJ_SLOTS; i++)
    if (t[i].k && t[i].private == private && t[i].n == an && memcmp(t[i].from, a, an) == 0) { t[i].last = 0; return t[i].k; }
  EVP_PKEY *k = an ? vjwt_read(private, a, an) : NULL;
  unsigned char *from = k ? (unsigned char *)malloc(an) : NULL;
  if (!from) { EVP_PKEY_free(k); return NULL; }
  memcpy(from, a, an);
  vjwt_clear(old);
  *old = (VJKey){ .private = private, .n = an, .from = from, .k = k };
  return k;
}

/* Whether k is a key for signatures of this kind, and long enough. */
static int vjwt_fits(const EVP_PKEY *k, int kind) {
  int id = EVP_PKEY_base_id(k);
  return kind == 2 ? id == EVP_PKEY_EC : kind == 3 ? id == EVP_PKEY_ED25519 : id == EVP_PKEY_RSA && EVP_PKEY_bits(k) >= 2048;
}

/* The padding of an RSA signature. */
static int vjwt_pad(EVP_PKEY_CTX *x, int kind, const EVP_MD *md) {
  if (kind == 0) return EVP_PKEY_CTX_set_rsa_padding(x, RSA_PKCS1_PADDING) == 1;
  if (kind != 1) return 1;
  return EVP_PKEY_CTX_set_rsa_padding(x, RSA_PKCS1_PSS_PADDING) == 1 && EVP_PKEY_CTX_set_rsa_pss_saltlen(x, EVP_MD_size(md)) == 1 &&
         EVP_PKEY_CTX_set_rsa_mgf1_md(x, md) == 1;
}

static int vjwt_verify(EVP_PKEY *k, int kind, const EVP_MD *md, const unsigned char *sig, size_t sn, const unsigned char *d, size_t dn) {
  unsigned char *der = NULL;
  if (kind == 2) {
    size_t n = ((size_t)EVP_PKEY_bits(k) + 7) / 8;
    if (sn != 2 * n) return 0;
    BIGNUM *r = BN_bin2bn(sig, (int)n, NULL), *s = BN_bin2bn(sig + n, (int)n, NULL);
    ECDSA_SIG *e = ECDSA_SIG_new();
    int m = -1;
    if (r && s && e && ECDSA_SIG_set0(e, r, s) == 1) { r = s = NULL; m = i2d_ECDSA_SIG(e, &der); }
    BN_free(r); BN_free(s); ECDSA_SIG_free(e);
    if (m <= 0) return 0;
    sig = der; sn = (size_t)m;
  }
  EVP_MD_CTX *m = EVP_MD_CTX_new();
  EVP_PKEY_CTX *x = NULL;
  int ok = m && EVP_DigestVerifyInit(m, &x, md, NULL, k) == 1 && vjwt_pad(x, kind, md) && EVP_DigestVerify(m, sig, sn, d, dn) == 1;
  EVP_MD_CTX_free(m);
  OPENSSL_free(der);
  return ok;
}

/* The signature in *out (malloc'd), and its length, or 0. */
static size_t vjwt_sign(EVP_PKEY *k, int kind, const EVP_MD *md, const unsigned char *d, size_t dn, unsigned char **out) {
  EVP_MD_CTX *m = EVP_MD_CTX_new();
  EVP_PKEY_CTX *x = NULL;
  size_t n = 0;
  unsigned char *o = NULL;
  int ok = m && EVP_DigestSignInit(m, &x, md, NULL, k) == 1 && vjwt_pad(x, kind, md) && EVP_DigestSign(m, NULL, &n, d, dn) == 1 &&
           (o = (unsigned char *)malloc(n)) != NULL && EVP_DigestSign(m, o, &n, d, dn) == 1;
  EVP_MD_CTX_free(m);
  if (ok && kind == 2) {
    size_t half = ((size_t)EVP_PKEY_bits(k) + 7) / 8;
    const unsigned char *at = o;
    ECDSA_SIG *e = d2i_ECDSA_SIG(NULL, &at, (long)n);
    unsigned char *raw = (unsigned char *)malloc(2 * half);
    const BIGNUM *r = NULL, *s = NULL;
    if (e) ECDSA_SIG_get0(e, &r, &s);
    ok = e && raw && BN_bn2binpad(r, raw, (int)half) == (int)half && BN_bn2binpad(s, raw + half, (int)half) == (int)half;
    ECDSA_SIG_free(e);
    free(o);
    o = raw; n = 2 * half;
  }
  if (!ok) { free(o); return 0; }
  *out = o;
  return n;
}

static int vcrypto(int op, const unsigned char *a, size_t an, const unsigned char *b, size_t bn,
                   const unsigned char *c, size_t cn, const unsigned char *d, size_t dn,
                   unsigned char **out, size_t *outn, char *err, size_t en) {
  *out = NULL; *outn = 0;
  if (op == 1 || op == 2 || op == 8 || op == 9) {
    const EVP_CIPHER *cipher = op <= 2 ? EVP_chacha20_poly1305() : an == 16 ? EVP_aes_128_gcm() : EVP_aes_256_gcm();
    const char *name = op <= 2 ? "ChaCha20-Poly1305" : "AES-GCM";
    int seal = op == 1 || op == 8;
    if (an != 32 && !(op >= 8 && an == 16)) { snprintf(err, en, op <= 2 ? "crypto: a key is 32 bytes, not %zu" : "crypto: a key is 16 or 32 bytes, not %zu", an); return -1; }
    if (bn != 12) { snprintf(err, en, "crypto: a nonce is 12 bytes, not %zu", bn); return -1; }
    if (!seal && dn < 16) { snprintf(err, en, "crypto: the message is shorter than its tag"); return -1; }
    /* OpenSSL takes an int length: refuse what it cannot take whole, so
       nothing is left unencrypted or uninitialised */
    if (cn > (size_t)INT_MAX || dn > (size_t)INT_MAX - 32) { snprintf(err, en, "crypto: at most 2 GB at a time"); return -1; }
    size_t textn = seal ? dn : dn - 16;
    unsigned char *o = (unsigned char *)malloc(textn + 16 + 1);
    EVP_CIPHER_CTX *x = EVP_CIPHER_CTX_new();
    int len = 0, ok = o && x;
    ok = ok && EVP_CipherInit_ex(x, cipher, NULL, NULL, NULL, seal) == 1;
    ok = ok && EVP_CIPHER_CTX_ctrl(x, EVP_CTRL_AEAD_SET_IVLEN, 12, NULL) == 1;
    ok = ok && EVP_CipherInit_ex(x, NULL, NULL, a, b, seal) == 1;
    ok = ok && (cn == 0 || EVP_CipherUpdate(x, NULL, &len, c, (int)cn) == 1);
    ok = ok && (textn == 0 || (EVP_CipherUpdate(x, o, &len, d, (int)textn) == 1 && (size_t)len == textn));
    if (ok && !seal) ok = EVP_CIPHER_CTX_ctrl(x, EVP_CTRL_AEAD_SET_TAG, 16, (void *)(d + textn)) == 1;
    int fin = ok ? EVP_CipherFinal_ex(x, o + textn, &len) : 0;
    if (ok && seal && fin == 1) ok = EVP_CIPHER_CTX_ctrl(x, EVP_CTRL_AEAD_GET_TAG, 16, o + textn) == 1;
    if (x) EVP_CIPHER_CTX_free(x);
    if (!ok || fin != 1) {
      free(o);
      if (ok && !seal) snprintf(err, en, "crypto: the message was changed, or the key, nonce or associated data is not the one it was sealed with");
      else snprintf(err, en, "crypto: %s failed", name);
      return -1;
    }
    *out = o; *outn = seal ? textn + 16 : textn;
    return 0;
  }
  if (op == 3 || op == 6) {
    if (an != 32) { snprintf(err, en, "crypto: a private key is 32 bytes, not %zu", an); return -1; }
    EVP_PKEY *k = EVP_PKEY_new_raw_private_key(op == 3 ? EVP_PKEY_ED25519 : EVP_PKEY_X25519, NULL, a, 32);
    unsigned char *o = (unsigned char *)malloc(32);
    size_t n = 32;
    int ok = k && o && EVP_PKEY_get_raw_public_key(k, o, &n) == 1 && n == 32;
    if (k) EVP_PKEY_free(k);
    if (!ok) { free(o); snprintf(err, en, "crypto: cannot make the public key"); return -1; }
    *out = o; *outn = 32;
    return 0;
  }
  if (op == 4) {
    if (an != 32) { snprintf(err, en, "crypto: a signing key is 32 bytes, not %zu", an); return -1; }
    EVP_PKEY *k = EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, NULL, a, 32);
    EVP_MD_CTX *m = EVP_MD_CTX_new();
    unsigned char *o = (unsigned char *)malloc(64);
    size_t n = 64;
    int ok = k && m && o && EVP_DigestSignInit(m, NULL, NULL, NULL, k) == 1 && EVP_DigestSign(m, o, &n, d, dn) == 1 && n == 64;
    if (m) EVP_MD_CTX_free(m);
    if (k) EVP_PKEY_free(k);
    if (!ok) { free(o); snprintf(err, en, "crypto: Ed25519 signing failed"); return -1; }
    *out = o; *outn = 64;
    return 0;
  }
  if (op == 5) {
    unsigned char *o = (unsigned char *)malloc(1);
    if (!o) { snprintf(err, en, "crypto: out of memory"); return -1; }
    o[0] = 0;
    if (an == 32 && cn == 64) {
      EVP_PKEY *k = EVP_PKEY_new_raw_public_key(EVP_PKEY_ED25519, NULL, a, 32);
      EVP_MD_CTX *m = EVP_MD_CTX_new();
      if (k && m && EVP_DigestVerifyInit(m, NULL, NULL, NULL, k) == 1 && EVP_DigestVerify(m, c, cn, d, dn) == 1) o[0] = 1;
      if (m) EVP_MD_CTX_free(m);
      if (k) EVP_PKEY_free(k);
      ERR_clear_error();
    }
    *out = o; *outn = 1;
    return 0;
  }
  if (op == 7) {
    if (an != 32 || bn != 32) { snprintf(err, en, "crypto: X25519 keys are 32 bytes"); return -1; }
    EVP_PKEY *k = EVP_PKEY_new_raw_private_key(EVP_PKEY_X25519, NULL, a, 32);
    EVP_PKEY *p = EVP_PKEY_new_raw_public_key(EVP_PKEY_X25519, NULL, b, 32);
    EVP_PKEY_CTX *x = k ? EVP_PKEY_CTX_new(k, NULL) : NULL;
    unsigned char *o = (unsigned char *)malloc(32);
    size_t n = 32;
    int ok = k && p && x && o && EVP_PKEY_derive_init(x) == 1 && EVP_PKEY_derive_set_peer(x, p) == 1 && EVP_PKEY_derive(x, o, &n) == 1 && n == 32;
    if (x) EVP_PKEY_CTX_free(x);
    if (p) EVP_PKEY_free(p);
    if (k) EVP_PKEY_free(k);
    if (ok) {
      unsigned char z = 0;
      for (int i = 0; i < 32; i++) z |= o[i];
      if (!z) ok = 0;
    }
    if (!ok) { free(o); ERR_clear_error(); snprintf(err, en, "crypto: no shared secret with that public key"); return -1; }
    *out = o; *outn = 32;
    return 0;
  }
  if (op == 10) {
    int chacha = cn == 1 && c[0] == 1;
    if (bn != 16 || (an != 32 && (chacha || an != 16))) { snprintf(err, en, "crypto: a header key is 16 or 32 bytes and its sample 16"); return -1; }
    unsigned char block[32], zero[5] = {0};
    int len = 0;
    EVP_CIPHER_CTX *x = EVP_CIPHER_CTX_new();
    unsigned char *o = (unsigned char *)malloc(5);
    int ok = x && o;
    if (chacha)   /* the sample is the block counter, then the nonce, as OpenSSL takes them */
      ok = ok && EVP_EncryptInit_ex(x, EVP_chacha20(), NULL, a, b) == 1 && EVP_EncryptUpdate(x, block, &len, zero, 5) == 1 && len == 5;
    else
      ok = ok && EVP_EncryptInit_ex(x, an == 16 ? EVP_aes_128_ecb() : EVP_aes_256_ecb(), NULL, a, NULL) == 1
              && EVP_CIPHER_CTX_set_padding(x, 0) == 1 && EVP_EncryptUpdate(x, block, &len, b, 16) == 1 && len == 16;
    if (x) EVP_CIPHER_CTX_free(x);
    if (!ok) { free(o); ERR_clear_error(); snprintf(err, en, "crypto: cannot make the header's mask"); return -1; }
    memcpy(o, block, 5);
    *out = o; *outn = 5;
    return 0;
  }
  if (op == 11) {
    const EVP_MD *md = cn == 2 && c[1] == 1 ? EVP_sha384() : EVP_sha256();
    size_t want = cn == 2 ? c[0] : 0, hn = (size_t)EVP_MD_size(md);
    if (want == 0 || an > INT_MAX || bn > 256) { snprintf(err, en, "crypto: HKDF-Expand of the wrong size"); return -1; }
    unsigned char *o = (unsigned char *)malloc(want), t[EVP_MAX_MD_SIZE], in[EVP_MAX_MD_SIZE + 256 + 1];
    int ok = o != NULL;
    size_t have = 0, tn = 0;
    for (unsigned char i = 1; ok && have < want; i++) {
      unsigned int m = 0;
      memcpy(in, t, tn);
      if (bn) memcpy(in + tn, b, bn);
      in[tn + bn] = i;
      ok = HMAC(md, a, (int)an, in, tn + bn + 1, t, &m) != NULL && m == hn;
      tn = hn;
      size_t k = want - have < hn ? want - have : hn;
      if (ok) memcpy(o + have, t, k);
      have += k;
    }
    OPENSSL_cleanse(t, sizeof t);
    OPENSSL_cleanse(in, sizeof in);
    if (!ok) { free(o); ERR_clear_error(); snprintf(err, en, "crypto: HKDF-Expand failed"); return -1; }
    *out = o; *outn = want;
    return 0;
  }
  if (op == 12) {
    if (cn != 4 || c[0] < 1 || c[0] > 24 || c[1] < 1 || c[2] < 1 || c[3] < 1) { snprintf(err, en, "crypto: scrypt cannot run with those settings"); return -1; }
    uint64_t n = (uint64_t)1 << c[0], r = c[1], p = c[2];
    unsigned char *o = (unsigned char *)malloc(c[3]);
    int ok = o && EVP_PBE_scrypt((const char *)a, an, b, bn, n, r, p, 128 * r * (n + p + 2) + 4096, o, c[3]) == 1;
    if (!ok) { free(o); ERR_clear_error(); snprintf(err, en, "crypto: scrypt failed: it needs %llu MB of memory", (unsigned long long)(128 * r * n >> 20)); return -1; }
    *out = o; *outn = c[3];
    return 0;
  }
  if (op == 13 || op == 14) {
    /* RFC 5915's ECPrivateKey with the curve and no public key, which OpenSSL
       then works out */
    unsigned char der[51] = { 0x30, 49, 2, 1, 1, 4, 32 };
    static const unsigned char curve[12] = { 0xa0, 10, 6, 8, 0x2a, 0x86, 0x48, 0xce, 0x3d, 3, 1, 7 };
    if (an != 32) { snprintf(err, en, "crypto: a private key is 32 bytes, not %zu", an); return -1; }
    memcpy(der + 7, a, 32);
    memcpy(der + 39, curve, sizeof curve);
    const unsigned char *at = der;
    EVP_PKEY *k = d2i_PrivateKey(EVP_PKEY_EC, NULL, &at, sizeof der);
    OPENSSL_cleanse(der, sizeof der);
    unsigned char *o = NULL, *spki = NULL;
    size_t n = 0;
    int ok = 0;
    if (k && op == 13) {
      int m = i2d_PUBKEY(k, &spki);   /* it ends with the point: 4, x, y */
      o = (unsigned char *)malloc(65);
      ok = o && m > 65 && spki[m - 65] == 4;
      if (ok) memcpy(o, spki + m - 65, n = 65);
      OPENSSL_free(spki);
    } else if (k) {
      EVP_MD_CTX *m = EVP_MD_CTX_new();
      ok = m && EVP_DigestSignInit(m, NULL, EVP_sha256(), NULL, k) == 1 && EVP_DigestSign(m, NULL, &n, d, dn) == 1;
      o = ok ? (unsigned char *)malloc(n) : NULL;
      ok = o && EVP_DigestSign(m, o, &n, d, dn) == 1;
      if (m) EVP_MD_CTX_free(m);
    }
    if (k) EVP_PKEY_free(k);
    if (!ok) { free(o); ERR_clear_error(); snprintf(err, en, "crypto: P-256 cannot use that private key"); return -1; }
    *out = o; *outn = n;
    return 0;
  }
  if (op >= 15 && op <= 17) {
    int kind = bn == 2 ? b[0] : -1;
    const EVP_MD *md = bn == 2 ? vjwt_hash(b[1]) : NULL;
    if (kind < 0 || kind > 3 || (kind == 3) != (md == NULL) || an > INT_MAX) { snprintf(err, en, "crypto: no such signature"); return -1; }
    EVP_PKEY *k = vjwt_get(op != 15, a, an);
    if (op != 15 && !k) { ERR_clear_error(); snprintf(err, en, "no private key in PEM without a password"); return -1; }
    int fits = k && vjwt_fits(k, kind);
    if (op == 15) {
      unsigned char *o = (unsigned char *)malloc(1);
      if (!o) { snprintf(err, en, "crypto: out of memory"); return -1; }
      o[0] = fits && vjwt_verify(k, kind, md, c, cn, d, dn);
      *out = o; *outn = 1;
    } else if (!fits) {
      snprintf(err, en, "the key is of another kind than the algorithm's, or an RSA key of less than 2048 bits");
    } else if (op == 16) {
      unsigned char *spki = NULL;
      int n = i2d_PUBKEY(k, &spki);
      unsigned char *o = n > 0 ? (unsigned char *)malloc((size_t)n) : NULL;
      if (o) { memcpy(o, spki, (size_t)n); *out = o; *outn = (size_t)n; }
      else snprintf(err, en, "cannot make the public key");
      OPENSSL_free(spki);
    } else if ((*outn = vjwt_sign(k, kind, md, d, dn, out)) == 0) {
      snprintf(err, en, "cannot sign with that key");
    }
    ERR_clear_error();
    return *outn ? 0 : -1;
  }
  snprintf(err, en, "crypto: unknown operation %d", op);
  return -1;
}

/* HKDF-Expand-Label with no context (RFC 8446, 7.1) */
static int vquic_label(int sha384, const unsigned char *secret, size_t sn, const char *label, unsigned char *out, size_t n) {
  unsigned char info[32], *o = NULL, want[2] = { (unsigned char)n, (unsigned char)sha384 };
  size_t ln = strlen(label), on = 0;
  char err[200];
  info[0] = 0; info[1] = (unsigned char)n; info[2] = (unsigned char)(6 + ln);
  memcpy(info + 3, "tls13 ", 6); memcpy(info + 9, label, ln); info[9 + ln] = 0;
  if (vcrypto(11, secret, sn, info, 10 + ln, want, 2, NULL, 0, &o, &on, err, sizeof err) != 0) return 0;
  memcpy(out, o, n);
  OPENSSL_cleanse(o, on);
  free(o);
  return 1;
}

/* ---------- QUIC packets (RFC 9001, section 5) ----------

   A connection protects each packet with the same keys, and setting a cipher
   up costs more than using it on a packet. So each thread keeps the ciphers
   of the keys it used last, set up. `keys` is a suite (1 AES-128-GCM, 2
   AES-256-GCM, 3 ChaCha20-Poly1305), the 12-byte IV, the header key and the
   key. */
#define VQK_MAX 77
typedef struct { int n, open; unsigned char keys[VQK_MAX]; EVP_CIPHER_CTX *aead, *head; } VQKeys;
enum { VQK_SLOTS = 64 };
static __thread VQKeys *vqk_tls;
static pthread_key_t vqk_key;
static pthread_once_t vqk_once = PTHREAD_ONCE_INIT;
static void vqk_clear(VQKeys *k) {
  EVP_CIPHER_CTX_free(k->aead);
  EVP_CIPHER_CTX_free(k->head);
  OPENSSL_cleanse(k, sizeof *k);
}
static void vqk_end(void *p) {
  VQKeys *t = (VQKeys *)p;
  for (int i = 0; i < VQK_SLOTS; i++) if (t[i].n) vqk_clear(&t[i]);
  free(t);
}
static void vqk_init(void) { pthread_key_create(&vqk_key, vqk_end); }
/* The ciphers of `keys`, to seal or to open with, or NULL. */
static VQKeys *vqk_find(const unsigned char *keys, size_t n, int open) {
  int suite = n ? keys[0] : 0;
  size_t kn = suite == 1 ? 16 : 32;
  if (suite < 1 || suite > 3 || n != 13 + 2 * kn) return NULL;
  VQKeys *t = vqk_tls;
  if (!t) {
    pthread_once(&vqk_once, vqk_init);
    t = (VQKeys *)calloc(VQK_SLOTS, sizeof *t);
    if (!t) return NULL;
    pthread_setspecific(vqk_key, t);
    vqk_tls = t;
  }
  /* the IV is as good as random */
  VQKeys *k = &t[(keys[1] ^ open) & (VQK_SLOTS - 1)];
  if (k->n == (int)n && k->open == open && memcmp(k->keys, keys, n) == 0) return k;
  if (k->n) vqk_clear(k);
  const EVP_CIPHER *c = suite == 1 ? EVP_aes_128_gcm() : suite == 2 ? EVP_aes_256_gcm() : EVP_chacha20_poly1305();
  const EVP_CIPHER *h = suite == 1 ? EVP_aes_128_ecb() : suite == 2 ? EVP_aes_256_ecb() : EVP_chacha20();
  k->n = (int)n; k->open = open;
  memcpy(k->keys, keys, n);
  k->aead = EVP_CIPHER_CTX_new();
  k->head = EVP_CIPHER_CTX_new();
  if (k->aead && k->head && EVP_CipherInit_ex(k->aead, c, NULL, keys + 13 + kn, NULL, !open) == 1 &&
      EVP_CIPHER_CTX_ctrl(k->aead, EVP_CTRL_AEAD_SET_IVLEN, 12, NULL) == 1 &&
      EVP_EncryptInit_ex(k->head, h, NULL, keys + 13, NULL) == 1 && EVP_CIPHER_CTX_set_padding(k->head, 0) == 1)
    return k;
  vqk_clear(k);
  ERR_clear_error();
  return NULL;
}
static int vqk_mask(VQKeys *k, const unsigned char *sample, unsigned char mask[32]) {
  static const unsigned char zero[5];
  int len = 0;
  if (k->keys[0] == 3)   /* the sample is the block counter, then the nonce, as OpenSSL takes them */
    return EVP_EncryptInit_ex(k->head, NULL, NULL, NULL, sample) == 1 && EVP_EncryptUpdate(k->head, mask, &len, zero, 5) == 1 && len == 5;
  return EVP_EncryptUpdate(k->head, mask, &len, sample, 16) == 1 && len == 16;
}
static void vqk_nonce(VQKeys *k, uint64_t pn, unsigned char iv[12]) {
  memcpy(iv, k->keys + 1, 12);
  for (int i = 0; i < 8; i++) iv[11 - i] ^= (unsigned char)(pn >> (8 * i));
}
/* Protect in place the packet p, n bytes: a header whose last pl bytes are
   the packet number pn, from `at` on, the payload, and 16 bytes for the tag. */
static int vquic_seal(const unsigned char *keys, size_t kn, uint64_t pn, unsigned char *p, size_t n, size_t at, int pl) {
  size_t head = at + (size_t)pl;
  if (pl < 1 || pl > 4 || n > INT_MAX || head + 16 > n || at + 20 > n) return -1;
  VQKeys *k = vqk_find(keys, kn, 0);
  if (!k) return -1;
  unsigned char iv[12], mask[32];
  int len = 0;
  size_t text = n - head - 16;
  vqk_nonce(k, pn, iv);
  if (EVP_CipherInit_ex(k->aead, NULL, NULL, NULL, iv, 1) != 1 || EVP_CipherUpdate(k->aead, NULL, &len, p, (int)head) != 1 ||
      EVP_CipherUpdate(k->aead, p + head, &len, p + head, (int)text) != 1 || EVP_CipherFinal_ex(k->aead, p + head + text, &len) != 1 ||
      EVP_CIPHER_CTX_ctrl(k->aead, EVP_CTRL_AEAD_GET_TAG, 16, p + head + text) != 1 || !vqk_mask(k, p + at + 4, mask)) {
    ERR_clear_error();
    return -1;
  }
  p[0] ^= mask[0] & (p[0] & 128 ? 15 : 31);
  for (int i = 0; i < pl; i++) p[at + (size_t)i] ^= mask[1 + i];
  return 0;
}
/* The reverse: the packet p, n bytes, whose number is at `at`; `largest` is
   the largest number received, `phase` the key phase these keys are for (-1:
   a long header, which has none). The header, its first `at` + 4 bytes at
   most, is written to head without its mask, the payload to out, which has
   room for n bytes. 0, 1 when it does not open, or 2, before trying, when it
   is of the other key phase. */
static int vquic_open(const unsigned char *keys, size_t kn, const unsigned char *p, size_t n, size_t at, int64_t largest, int phase,
                      unsigned char *first, uint64_t *number, unsigned char *out, size_t *outn) {
  if (n > INT_MAX || at + 20 > n || at > 600) return 1;
  VQKeys *k = vqk_find(keys, kn, 1);
  unsigned char mask[32], head[604], iv[12];
  if (!k || !vqk_mask(k, p + at + 4, mask)) { ERR_clear_error(); return 1; }
  memcpy(head, p, at + 4);
  head[0] ^= mask[0] & (p[0] & 128 ? 15 : 31);
  *first = head[0];
  if (phase >= 0 && (head[0] >> 2 & 1) != phase) return 2;
  int pl = (head[0] & 3) + 1, len = 0;
  uint64_t cut = 0;
  for (int i = 0; i < pl; i++) { head[at + (size_t)i] ^= mask[1 + i]; cut = cut << 8 | head[at + (size_t)i]; }
  /* the nearest number to the one after the largest (RFC 9000, A.3) */
  int64_t want = largest + 1, win = (int64_t)1 << (8 * pl), pn = (int64_t)(((uint64_t)want & ~(uint64_t)(win - 1)) | cut);
  if (pn <= want - win / 2 && pn < ((int64_t)1 << 62) - win) pn += win;
  else if (pn > want + win / 2 && pn >= win) pn -= win;
  size_t hn = at + (size_t)pl, text = n - hn - 16;
  vqk_nonce(k, (uint64_t)pn, iv);
  if (EVP_CipherInit_ex(k->aead, NULL, NULL, NULL, iv, 0) != 1 || EVP_CipherUpdate(k->aead, NULL, &len, head, (int)hn) != 1 ||
      EVP_CipherUpdate(k->aead, out, &len, p + hn, (int)text) != 1 ||
      EVP_CIPHER_CTX_ctrl(k->aead, EVP_CTRL_AEAD_SET_TAG, 16, (void *)(p + hn + text)) != 1 || EVP_CipherFinal_ex(k->aead, out + text, &len) != 1) {
    ERR_clear_error();
    return 1;
  }
  *number = (uint64_t)pn; *outn = text;
  return 0;
}

/* ---------- the TLS handshake of a QUIC connection ----------

   QUIC (the quic module, in Limen) carries TLS 1.3's handshake messages in
   its own packets and encrypts with the secrets the handshake agrees on.
   OpenSSL does the handshake alone, through SSL_set_quic_tls_cbs since 3.5
   and as told at vquic_hooks before: nothing here touches a socket. A step hands it the peer's
   messages of one level and gives back what happened, as a list of events,
   each a kind, a level (OpenSSL's: 0 initial, 2 handshake, 3 application),
   a 3-byte length and that many bytes:

     1  handshake messages to send, at the level
     2  the secret the peer's packets of the level are protected with, and
     3  the one for this end's: a byte for the cipher suite (1 AES-128-GCM,
        2 AES-256-GCM, 3 ChaCha20-Poly1305), then the secret
     4  the peer's transport parameters
     5  a TLS alert to close the connection with: one byte
     6  the handshake is done: the protocol agreed on (ALPN)
     7  it failed: why */
typedef struct VQuicBuf { unsigned char *p; size_t n, cap; } VQuicBuf;
typedef struct VQuic {
  struct VQuic *next;   /* a server's: the next in its table */
  int64_t id;
  SSL *ssl;
  int server, done, failed;
  int rl, wl;           /* the levels read and written now */
  VQuicBuf in[4];       /* what came at each level and was not read */
  size_t lent;          /* bytes of in[rl] OpenSSL is reading */
  VQuicBuf ev;          /* the events of this step */
  unsigned char *tp;    /* our transport parameters: OpenSSL keeps the pointer */
  size_t tn;
#ifdef VQUIC_HOOKS
  /* the records OpenSSL reads are protected with the peer's secret: its
     suite, key, IV and the number of the next record */
  int suite, met;
  unsigned char key[32], iv[12];
  uint64_t seq;
#endif
} VQuic;
/* A server's: its context, and its connections by the id quic gives each */
typedef struct VQuicServer { SSL_CTX *ctx; pthread_mutex_t mu; VQuic *table[256]; } VQuicServer;

static int vquic_put(VQuicBuf *b, const void *p, size_t n) {
  if (b->n + n > b->cap) {
    size_t cap = b->cap ? b->cap : 1024;
    while (cap < b->n + n) cap *= 2;
    unsigned char *q = (unsigned char *)realloc(b->p, cap);
    if (!q) return 0;
    b->p = q; b->cap = cap;
  }
  if (n) memcpy(b->p + b->n, p, n);
  b->n += n;
  return 1;
}
static int vquic_event(VQuic *q, int kind, int level, const void *a, size_t an, const void *b, size_t bn) {
  size_t n = an + bn;
  if (n > 0xffffff) return 0;
  unsigned char h[5] = { (unsigned char)kind, (unsigned char)level, (unsigned char)(n >> 16), (unsigned char)(n >> 8), (unsigned char)n };
  return vquic_put(&q->ev, h, 5) && vquic_put(&q->ev, a, an) && vquic_put(&q->ev, b, bn);
}
static void vquic_free(VQuic *q) {
  if (!q) return;
  SSL_free(q->ssl);
  for (int i = 0; i < 4; i++) free(q->in[i].p);
  if (q->ev.p) OPENSSL_cleanse(q->ev.p, q->ev.cap);
  free(q->ev.p);
  free(q->tp);
#ifdef VQUIC_HOOKS
  OPENSSL_cleanse(q->key, sizeof q->key);
#endif
  free(q);
}
static void vquic_server_free(VQuicServer *s) {
  if (!s) return;
  for (int i = 0; i < 256; i++)
    for (VQuic *q = s->table[i], *n; q; q = n) { n = q->next; vquic_free(q); }
  SSL_CTX_free(s->ctx);
  pthread_mutex_destroy(&s->mu);
  free(s);
}

static VQuic *vquic_made(SSL *ssl, int server, const unsigned char *tp, size_t tn, char *err, size_t en) {
  VQuic *q = (VQuic *)calloc(1, sizeof *q);
  if (q) { q->ssl = ssl; q->server = server; q->tp = (unsigned char *)malloc(tn ? tn : 1); q->tn = tn; }
  if (!q || !q->tp) { if (q) vquic_free(q); else SSL_free(ssl); snprintf(err, en, "quic: out of memory"); return NULL; }
  if (tn) memcpy(q->tp, tp, tn);
  if (server) SSL_set_accept_state(ssl); else SSL_set_connect_state(ssl);
  return q;
}
#ifndef VQUIC_HOOKS
#include <openssl/core_dispatch.h>
static int vquic_cb_send(SSL *s, const unsigned char *buf, size_t n, size_t *used, void *arg) {
  (void)s;
  VQuic *q = (VQuic *)arg;
  if (!vquic_event(q, 1, q->wl, buf, n, NULL, 0)) return 0;
  *used = n;
  return 1;
}
static int vquic_cb_recv(SSL *s, const unsigned char **buf, size_t *n, void *arg) {
  (void)s;
  VQuic *q = (VQuic *)arg;
  q->lent = q->in[q->rl].n;
  *buf = q->in[q->rl].p;
  *n = q->lent;
  return 1;
}
static int vquic_cb_release(SSL *s, size_t n, void *arg) {
  (void)s;
  VQuic *q = (VQuic *)arg;
  VQuicBuf *b = &q->in[q->rl];
  if (n > b->n) return 0;
  memmove(b->p, b->p + n, b->n - n);
  b->n -= n;
  return 1;
}
static int vquic_cb_secret(SSL *s, uint32_t level, int write, const unsigned char *secret, size_t n, void *arg) {
  VQuic *q = (VQuic *)arg;
  if (level > 3) return 0;
  const SSL_CIPHER *c = SSL_get_pending_cipher(s);
  if (!c) c = SSL_get_current_cipher(s);
  unsigned id = c ? SSL_CIPHER_get_protocol_id(c) : 0;
  if (id < 0x1301 || id > 0x1303) return 0;
  unsigned char suite = (unsigned char)(id - 0x1300);
  if (write) q->wl = (int)level; else q->rl = (int)level;
  return vquic_event(q, write ? 3 : 2, (int)level, &suite, 1, secret, n);
}
static int vquic_cb_params(SSL *s, const unsigned char *p, size_t n, void *arg) {
  (void)s;
  return vquic_event((VQuic *)arg, 4, 0, p, n, NULL, 0);
}
static int vquic_cb_alert(SSL *s, unsigned char code, void *arg) {
  (void)s;
  return vquic_event((VQuic *)arg, 5, 0, &code, 1, NULL, 0);
}
static const OSSL_DISPATCH vquic_cbs[] = {
  { OSSL_FUNC_SSL_QUIC_TLS_CRYPTO_SEND, (void (*)(void))vquic_cb_send },
  { OSSL_FUNC_SSL_QUIC_TLS_CRYPTO_RECV_RCD, (void (*)(void))vquic_cb_recv },
  { OSSL_FUNC_SSL_QUIC_TLS_CRYPTO_RELEASE_RCD, (void (*)(void))vquic_cb_release },
  { OSSL_FUNC_SSL_QUIC_TLS_YIELD_SECRET, (void (*)(void))vquic_cb_secret },
  { OSSL_FUNC_SSL_QUIC_TLS_GOT_TRANSPORT_PARAMS, (void (*)(void))vquic_cb_params },
  { OSSL_FUNC_SSL_QUIC_TLS_ALERT, (void (*)(void))vquic_cb_alert },
  { 0, NULL }
};
static VQuic *vquic_new(SSL *ssl, int server, const unsigned char *tp, size_t tn, char *err, size_t en) {
  VQuic *q = vquic_made(ssl, server, tp, tn, err, en);
  if (q && (SSL_set_quic_tls_cbs(ssl, vquic_cbs, q) != 1 || SSL_set_quic_tls_transport_params(ssl, q->tp, tn) != 1)) {
    vquic_free(q); vtls_queue_err(err, en, "cannot start a QUIC handshake");
    return NULL;
  }
  return q;
}
static int vquic_feed(VQuic *q, int level, const unsigned char *p, size_t n) { return vquic_put(&q->in[level], p, n); }
static int vquic_late(VQuic *q) { return q->in[q->rl].n > 0; }
#else
/* An OpenSSL without QUIC's functions does TLS 1.3 over records, so it gets
   records. What it writes goes nowhere: the messages in them come from its
   message callback, which has them before they are encrypted. What it reads
   are the peer's messages wrapped in records here, the way the peer would
   have, with keys made from the peer's traffic secret. The secrets come from
   the key log callback, and the transport parameters are an extension of
   ours. */
#define VQUIC_PARAMS 57   /* the extension quic_transport_parameters */
static int vquic_index = -1;
static pthread_once_t vquic_once = PTHREAD_ONCE_INIT;
static void vquic_index_init(void) { vquic_index = SSL_get_ex_new_index(0, NULL, NULL, NULL, NULL); }
static VQuic *vquic_of(const SSL *s) { return vquic_index < 0 ? NULL : (VQuic *)SSL_get_ex_data(s, vquic_index); }

static void vquic_secret(const SSL *s, const char *line) {
  VQuic *q = vquic_of(s);
  if (!q) return;
  static const struct { const char *name; int server, level; } kinds[] = {
    { "CLIENT_HANDSHAKE_TRAFFIC_SECRET ", 0, 2 }, { "SERVER_HANDSHAKE_TRAFFIC_SECRET ", 1, 2 },
    { "CLIENT_TRAFFIC_SECRET_0 ", 0, 3 }, { "SERVER_TRAFFIC_SECRET_0 ", 1, 3 } };
  for (int i = 0; i < 4; i++) {
    unsigned char secret[EVP_MAX_MD_SIZE];
    size_t n = 0;
    int is = vtls_logged(line, kinds[i].name, secret, &n);
    if (is == 0) continue;
    const SSL_CIPHER *c = SSL_get_pending_cipher(s);
    if (!c) c = SSL_get_current_cipher(s);
    unsigned id = c ? SSL_CIPHER_get_protocol_id(c) : 0;
    if (is < 0 || id < 0x1301 || id > 0x1303) { q->failed = 1; return; }
    unsigned char suite = (unsigned char)(id - 0x1300);
    int write = kinds[i].server == q->server;
    if (!write) {
      q->suite = suite; q->seq = 0; q->rl = kinds[i].level;
      if (!vquic_label(suite == 2, secret, n, "key", q->key, suite == 1 ? 16 : 32) || !vquic_label(suite == 2, secret, n, "iv", q->iv, 12)) q->failed = 1;
    }
    if (!vquic_event(q, write ? 3 : 2, kinds[i].level, &suite, 1, secret, n)) q->failed = 1;
    OPENSSL_cleanse(secret, sizeof secret);
    return;
  }
}
static int vquic_ext_add(SSL *s, unsigned int ext, unsigned int context, const unsigned char **out, size_t *n, X509 *x, size_t chain, int *al, void *arg) {
  (void)ext; (void)context; (void)x; (void)chain; (void)al; (void)arg;
  VQuic *q = vquic_of(s);
  if (!q) return 0;
  *out = q->tp; *n = q->tn;
  return 1;
}
static int vquic_ext_parse(SSL *s, unsigned int ext, unsigned int context, const unsigned char *in, size_t n, X509 *x, size_t chain, int *al, void *arg) {
  (void)ext; (void)context; (void)x; (void)chain; (void)arg;
  VQuic *q = vquic_of(s);
  if (!q) return 1;
  /* a client that is asked for another key share sends them twice */
  if (!q->met && !vquic_event(q, 4, 0, in, n, NULL, 0)) { *al = SSL_AD_INTERNAL_ERROR; return 0; }
  q->met = 1;
  return 1;
}
static void vquic_hooks(SSL_CTX *c) {
  pthread_once(&vquic_once, vquic_index_init);
  SSL_CTX_set_keylog_callback(c, vquic_secret);
  (void)SSL_CTX_add_custom_ext(c, VQUIC_PARAMS, SSL_EXT_CLIENT_HELLO | SSL_EXT_TLS1_3_ENCRYPTED_EXTENSIONS, vquic_ext_add, NULL, NULL, vquic_ext_parse, NULL);
}
static void vquic_message(int write, int version, int type, const void *buf, size_t n, SSL *s, void *arg) {
  (void)version; (void)s;
  VQuic *q = (VQuic *)arg;
  const unsigned char *p = (const unsigned char *)buf;
  if (!write || !n) return;
  if (type == SSL3_RT_ALERT && n == 2 && p[1] != SSL3_AD_CLOSE_NOTIFY) (void)vquic_event(q, 5, 0, p + 1, 1, NULL, 0);
  if (type != SSL3_RT_HANDSHAKE) return;
  int level = p[0] == SSL3_MT_CLIENT_HELLO || p[0] == SSL3_MT_SERVER_HELLO ? 0 : p[0] == SSL3_MT_NEWSESSION_TICKET || p[0] == SSL3_MT_KEY_UPDATE ? 3 : 2;
  if (!vquic_event(q, 1, level, p, n, NULL, 0)) q->failed = 1;
}
static VQuic *vquic_new(SSL *ssl, int server, const unsigned char *tp, size_t tn, char *err, size_t en) {
  VQuic *q = vquic_made(ssl, server, tp, tn, err, en);
  if (!q) return NULL;
  BIO *in = BIO_new(BIO_s_mem()), *out = BIO_new(BIO_s_null());
  if (!in || !out) { BIO_free(in); BIO_free(out); vquic_free(q); snprintf(err, en, "quic: out of memory"); return NULL; }
  SSL_set_bio(ssl, in, out);
  SSL_clear_options(ssl, SSL_OP_ENABLE_MIDDLEBOX_COMPAT);   /* RFC 9001, 8.4 */
  SSL_set_msg_callback(ssl, vquic_message);
  SSL_set_msg_callback_arg(ssl, q);
  if (vquic_index < 0 || SSL_set_ex_data(ssl, vquic_index, q) != 1 || SSL_set_min_proto_version(ssl, TLS1_3_VERSION) != 1) {
    vquic_free(q); vtls_queue_err(err, en, "cannot start a QUIC handshake");
    return NULL;
  }
  return q;
}
/* The peer's messages, as the records OpenSSL waits for */
static int vquic_feed(VQuic *q, int level, const unsigned char *p, size_t n) {
  BIO *in = SSL_get_rbio(q->ssl);
  if (level != 0 && level != q->rl) return 0;
  while (n) {
    size_t k = n < 16000 ? n : 16000, on = 0;
    if (level == 0) {
      unsigned char h[5] = { SSL3_RT_HANDSHAKE, 3, 3, (unsigned char)(k >> 8), (unsigned char)k };
      if (BIO_write(in, h, 5) != 5 || BIO_write(in, p, (int)k) != (int)k) return 0;
    } else {
      unsigned char *plain = (unsigned char *)malloc(k + 1), *o = NULL, nonce[12];
      unsigned char h[5] = { SSL3_RT_APPLICATION_DATA, 3, 3, (unsigned char)((k + 17) >> 8), (unsigned char)(k + 17) };
      char err[200];
      if (!plain) return 0;
      memcpy(plain, p, k);
      plain[k] = SSL3_RT_HANDSHAKE;   /* the record's true type */
      memcpy(nonce, q->iv, 12);
      for (int i = 0; i < 8; i++) nonce[11 - i] ^= (unsigned char)(q->seq >> (8 * i));
      q->seq++;
      int ok = vcrypto(q->suite == 3 ? 1 : 8, q->key, q->suite == 1 ? 16 : 32, nonce, 12, h, 5, plain, k + 1, &o, &on, err, sizeof err) == 0;
      ok = ok && BIO_write(in, h, 5) == 5 && BIO_write(in, o, (int)on) == (int)on;
      free(o); free(plain);
      if (!ok) return 0;
    }
    p += k; n -= k;
  }
  return 1;
}
static int vquic_late(VQuic *q) { return BIO_pending(SSL_get_rbio(q->ssl)) > 0; }
#endif

/* A client's handshake: with's trust and certificate (NULL: the default),
   the server checked against host, offering the protocols in alpn (wire
   form) and the transport parameters in tp. NULL with err set on failure. */
static VQuic *vquic_client(const VTlsClient *with, const char *host, const unsigned char *alpn, size_t an, const unsigned char *tp, size_t tn, char *err, size_t en) {
  VTls *t = vtls_client(with, -1, host, 1, err, en);
  if (!t) return NULL;
  SSL *ssl = t->ssl;
  pthread_mutex_destroy(&t->mu);
  free(t);
  if (SSL_set_alpn_protos(ssl, alpn, (unsigned)an) != 0) { SSL_free(ssl); vtls_queue_err(err, en, "cannot set the protocols to offer"); return NULL; }
  return vquic_new(ssl, 0, tp, tn, err, en);
}
static int vquic_alpn_must(SSL *s, const unsigned char **out, unsigned char *outlen, const unsigned char *in, unsigned int inlen, void *arg) {
  /* QUIC has no connection without a protocol agreed on (RFC 9001, 8.1) */
  int r = vtls_alpn_select(s, out, outlen, in, inlen, arg);
  return r == SSL_TLSEXT_ERR_OK ? r : SSL_TLSEXT_ERR_ALERT_FATAL;
}
static VQuicServer *vquic_server(const char *cert, size_t cl, const char *key, size_t kl, const unsigned char *alpn, size_t an, char *err, size_t en) {
  if (!an) { snprintf(err, en, "quic: a server needs a protocol to agree on"); return NULL; }
  SSL_CTX *c = vtls_server_ctx(cert, cl, key, kl, alpn, an, err, en);
  if (!c) return NULL;
  VQuicServer *s = (VQuicServer *)calloc(1, sizeof *s);
  if (!s) { SSL_CTX_free(c); snprintf(err, en, "quic: out of memory"); return NULL; }
  SSL_CTX_set_alpn_select_cb(c, vquic_alpn_must, SSL_CTX_get_ex_data(c, vtls_alpn_index));
  s->ctx = c;
  pthread_mutex_init(&s->mu, NULL);
  return s;
}
/* The server's connection id, taken out of its table when take is 1 */
static VQuic *vquic_find(VQuicServer *s, int64_t id, int take) {
  pthread_mutex_lock(&s->mu);
  VQuic **at = &s->table[(uint64_t)id % 256];
  while (*at && (*at)->id != id) at = &(*at)->next;
  VQuic *q = *at;
  if (q && take) *at = q->next;
  pthread_mutex_unlock(&s->mu);
  return q;
}
static int vquic_accept(VQuicServer *s, int64_t id, const unsigned char *tp, size_t tn, char *err, size_t en) {
  SSL *ssl = SSL_new(s->ctx);
  if (!ssl) { vtls_queue_err(err, en, "cannot start a session"); return 0; }
  VQuic *q = vquic_new(ssl, 1, tp, tn, err, en);
  if (!q) return 0;
  q->id = id;
  pthread_mutex_lock(&s->mu);
  q->next = s->table[(uint64_t)id % 256];
  s->table[(uint64_t)id % 256] = q;
  pthread_mutex_unlock(&s->mu);
  return 1;
}

/* Hand the n bytes at p, which came at level, to the handshake and take it
   as far as it goes: its events are in q->ev. One task at a time. */
static void vquic_step(VQuic *q, int level, const unsigned char *p, size_t n) {
  q->ev.n = 0;
  if (q->failed) return;
  ERR_clear_error();
  char why[300] = "";
  int ok = level >= 0 && level < 4 && vquic_feed(q, level, p, n);
  if (ok && !q->done) {
    int r = SSL_do_handshake(q->ssl);
    if (r == 1) {
      const unsigned char *a = NULL; unsigned an = 0;
      SSL_get0_alpn_selected(q->ssl, &a, &an);
      q->done = 1;
#ifdef VQUIC_HOOKS
      if (!q->met) {
        unsigned char missing = 109;   /* missing_extension (RFC 9001, 8.2) */
        (void)vquic_event(q, 5, 0, &missing, 1, NULL, 0);
        snprintf(why, sizeof why, "tls: the peer sent no QUIC transport parameters");
      }
#endif
      ok = !why[0] && vquic_event(q, 6, 0, a, a ? an : 0, NULL, 0);
    } else {
      int e = SSL_get_error(q->ssl, r);
      if (e != SSL_ERROR_WANT_READ && e != SSL_ERROR_WANT_WRITE) {
        VTls t = { .ssl = q->ssl, .server = q->server };
        errno = 0;
        vtls_fail(&t, e, why, sizeof why);
        ok = 0;
      }
    }
  }
  if (ok && q->done && vquic_late(q)) {
    /* after the handshake: a client's session tickets */
    char c;
    int r = SSL_read(q->ssl, &c, 1), e = r > 0 ? SSL_ERROR_SSL : SSL_get_error(q->ssl, r);
    if (e != SSL_ERROR_WANT_READ && e != SSL_ERROR_WANT_WRITE) { snprintf(why, sizeof why, "tls: a message out of place after the handshake"); ok = 0; }
  }
  ERR_clear_error();
  if (!ok || q->failed) {
    q->failed = 1;
    if (!why[0]) snprintf(why, sizeof why, "tls: the handshake failed");
    (void)vquic_event(q, 7, 0, why, strlen(why), NULL, 0);
  }
}
