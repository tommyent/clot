// A narrow door to transcribe.cpp: one model, one session, whole clips, worked out on a thread of its own so that
// a busy graphics chip never holds up the rest. Only the newest clip counts.
#include "transcribe.h"
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

static struct transcribe_session *session;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t moved = PTHREAD_COND_INITIALIZER;
static float *pcm;         // the clip waiting for the worker, which takes it over
static size_t pcm_n;
static char *vocab;        // one term per line
static uint64_t wanted, finished;
static bool busy;
static _Atomic bool clean;
static char *text;         // the answer to `finished`; NULL when the model failed
static size_t head_n, head_cut;  // bytes of `text` that are finished sentences, and the samples they took; 0 for none

static void quiet(transcribe_log_level level, const char *msg, void *u) { (void)level; (void)msg; (void)u; }

static struct timespec in_ms(double ms) { return (struct timespec){(time_t)(ms / 1000), (long)((ms - (long)(ms / 1000) * 1000.0) * 1e6)}; }

static void shut(void) {
    pthread_mutex_lock(&lock);
    while (busy) pthread_cond_wait(&moved, &lock);
    transcribe_session_free(session);
    session = NULL;
    pthread_mutex_unlock(&lock);
}

/// "Dr." and "p.m." end with a full stop, but not a sentence.
static bool abbreviation(const char *w, size_t n) {
    static const char *const known[] = {"Dr.", "Mr.", "Mrs.", "Ms.", "St.", "Prof.", "Jr.", "Sr.", "vs.", "etc.", "No.", "Inc.", "Ltd.", "Co.", "approx."};
    if (w[n - 1] != '.') return false;
    if (n <= 2 || memchr(w, '.', n - 1)) return true;
    for (size_t i = 0; i < sizeof known / sizeof *known; i++)
        if (strcasecmp(w, known[i]) == 0) return true;
    return false;
}

/// The last sentence end with at least a second of talk after it: more sound won't change what comes before.
/// The cut goes in the quietest spot between the two sentences.
static void find_head(const char *full, const float *sound, size_t n, size_t *bytes, size_t *cut) {
    size_t at = 0;
    int64_t len_ms = (int64_t)n / 16;
    struct transcribe_word w, next;
    transcribe_word_init(&w);
    transcribe_word_init(&next);
    int count = transcribe_n_words(session);
    for (int i = 0; i + 1 < count; i++) {
        if (transcribe_get_word(session, i, &w) != TRANSCRIBE_OK || !w.text) return;
        const char *word = w.text + strspn(w.text, " ");
        size_t k = strlen(word);
        const char *hit = strstr(full + at, word);
        if (!k || !hit) return;
        at = (size_t)(hit - full) + k;
        if (!strchr(".?!", word[k - 1]) || (full[at] && full[at] != ' ') || abbreviation(word, k)) continue;
        if (transcribe_get_word(session, i + 1, &next) != TRANSCRIBE_OK || next.t0_ms > len_ms - 1000) return;
        int64_t from = (w.t1_ms - 120) * 16, to = next.t0_ms * 16, best = -1;
        if (from < w.t0_ms * 16) from = w.t0_ms * 16;
        if (from < 0) from = 0;
        double least = 0;
        for (int64_t s = from; s + 960 <= to && s + 960 <= (int64_t)n; s += 160) {
            double sum = 0;
            for (int j = 0; j < 960; j++) sum += sound[s + j] * sound[s + j];
            if (best < 0 || sum < least) { least = sum; best = s + 480; }
        }
        if (best > 0) { *bytes = at; *cut = (size_t)best; }
    }
}

static char *run(const float *sound, size_t n, char *words, size_t *bytes, size_t *cut) {
    const char *terms[512];
    int count = 0;
    for (char *w = strtok(words, "\n"); w && count < 512; w = strtok(NULL, "\n")) terms[count++] = w;
    struct transcribe_run_params p;
    transcribe_run_params_init(&p);
    p.vocabulary = count ? terms : NULL;
    p.n_vocabulary = count;
    if (transcribe_model_supports(transcribe_get_model(session), TRANSCRIBE_FEATURE_TRANSCRIPT_STYLE)) {  // Cohere
        p.transcript_style = clean ? TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN : TRANSCRIBE_TRANSCRIPT_STYLE_VERBATIM;
        p.timestamps = TRANSCRIBE_TIMESTAMPS_WORD;  // for find_head
        p.language = "en";
    }
    if (transcribe_run(session, sound, (int)n, &p) != TRANSCRIBE_OK) return NULL;
    const char *t = transcribe_full_text(session);
    if (t) find_head(t, sound, n, bytes, cut);
    return strdup(t ? t : "");
}

static void *work(void *u) {
    (void)u;
    pthread_setname_np("clot.local");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);  // someone is waiting for these words
    pthread_mutex_lock(&lock);
    for (;;) {
        while (!pcm) pthread_cond_wait(&moved, &lock);
        float *sound = pcm;
        char *words = vocab;
        size_t n = pcm_n;
        uint64_t id = wanted;
        pcm = NULL;
        vocab = NULL;
        busy = session != NULL;
        char *t = NULL;
        size_t bytes = 0, cut = 0;
        if (busy) {
            pthread_mutex_unlock(&lock);
            t = run(sound, n, words, &bytes, &cut);
            pthread_mutex_lock(&lock);
        }
        free(sound);
        free(words);
        free(text);
        text = t;
        head_n = bytes;
        head_cut = cut;
        finished = id;
        busy = false;
        pthread_cond_broadcast(&moved);
    }
    return NULL;
}

int32_t clot_local_open(const char *path) {
    static int ready;
    if (!ready) {
        transcribe_log_set(quiet, NULL);
        ready = transcribe_init_backends_default() == TRANSCRIBE_OK;
    }
    shut();
    struct transcribe_session *s = NULL;
    int32_t st = transcribe_open(path, NULL, NULL, &s);
    pthread_mutex_lock(&lock);
    session = s;
    pthread_mutex_unlock(&lock);
    // Metal aborts at exit while a model is loaded, and registers its own exit step on the first load. Go before it.
    static int hooked;
    if (!hooked) hooked = atexit(shut) == 0;
    return st;
}

void clot_local_clean(bool on) { clean = on; }

/// Starts on this clip. One that is still waiting its turn is dropped; one being worked out finishes first.
void clot_local_start(const float *sound, size_t n, const uint8_t *terms, size_t terms_n) {
    static bool started;
    pthread_t t;
    if (!started) started = pthread_create(&t, NULL, work, NULL) == 0 && pthread_detach(t) == 0;
    float *copy = malloc(n * sizeof *copy + 1);
    if (!copy) abort();
    memcpy(copy, sound, n * sizeof *copy);
    pthread_mutex_lock(&lock);
    free(pcm);
    free(vocab);
    pcm = copy;
    pcm_n = n;
    vocab = strndup((const char *)terms, terms_n);
    wanted++;
    pthread_cond_broadcast(&moved);
    pthread_mutex_unlock(&lock);
}

/// The finished sentences of the clip last started, taken out of its text. Their length, 0 for none, -1 when not ready.
/// `clot_local_cut` then says how many samples they covered.
int64_t clot_local_head(uint8_t *out, size_t cap) {
    pthread_mutex_lock(&lock);
    int64_t r = finished != wanted ? -1 : 0;
    if (r == 0 && text && head_n && head_n <= cap) {
        r = (int64_t)head_n;
        memcpy(out, text, head_n);
        memmove(text, text + head_n, strlen(text) - head_n + 1);
        head_n = 0;
    }
    pthread_mutex_unlock(&lock);
    return r;
}
uint64_t clot_local_cut(void) { return head_cut; }

/// Waits up to `ms` for the clip last started. The text's length, -1 when it is not ready yet, -2 when the model failed.
int64_t clot_local_result(double ms, uint8_t *out, size_t cap) {
    struct timespec now, left = in_ms(ms);
    clock_gettime(CLOCK_REALTIME, &now);
    struct timespec end = {now.tv_sec + left.tv_sec + (now.tv_nsec + left.tv_nsec) / 1000000000, (now.tv_nsec + left.tv_nsec) % 1000000000};
    pthread_mutex_lock(&lock);
    while (finished != wanted && pthread_cond_timedwait(&moved, &lock, &end) == 0) {}
    int64_t r = finished != wanted ? -1 : -2;
    if (r == -2 && text && strlen(text) <= cap) {
        r = (int64_t)strlen(text);
        memcpy(out, text, (size_t)r);
    }
    pthread_mutex_unlock(&lock);
    return r;
}
