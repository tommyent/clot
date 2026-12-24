// A narrow door to transcribe.cpp: one model, one session, whole clips.
#include "transcribe.h"
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static struct transcribe_session *session;

static void quiet(transcribe_log_level level, const char *msg, void *u) { (void)level; (void)msg; (void)u; }

static void shut(void) { transcribe_session_free(session); session = NULL; }

int32_t clot_local_open(const char *path) {
    static int ready;
    if (!ready) {
        transcribe_log_set(quiet, NULL);
        ready = transcribe_init_backends_default() == TRANSCRIBE_OK;
    }
    shut();
    int32_t st = transcribe_open(path, NULL, NULL, &session);
    // Metal aborts at exit while a model is loaded, and registers its own exit step on the first load. Go before it.
    static int hooked;
    if (!hooked) hooked = atexit(shut) == 0;
    return st;
}

/// `vocab` is one term per line. Returns the text's length, or a negative number.
int64_t clot_local_run(const float *pcm, size_t n, const uint8_t *vocab, size_t vocab_n, uint8_t *out, size_t cap) {
    if (!session) return -1;
    static char words[16384];
    const char *terms[512];
    int count = 0;
    if (vocab_n < sizeof words) {
        memcpy(words, vocab, vocab_n);
        words[vocab_n] = 0;
        for (char *w = strtok(words, "\n"); w && count < 512; w = strtok(NULL, "\n")) terms[count++] = w;
    }
    struct transcribe_run_params p;
    transcribe_run_params_init(&p);
    p.vocabulary = count ? terms : NULL;
    p.n_vocabulary = count;
    int st = transcribe_run(session, pcm, (int)n, &p);
    if (st != TRANSCRIBE_OK) return -(int64_t)st;
    const char *t = transcribe_full_text(session);
    size_t len = t ? strlen(t) : 0;
    if (len > cap) return -1;
    memcpy(out, t, len);
    return (int64_t)len;
}
