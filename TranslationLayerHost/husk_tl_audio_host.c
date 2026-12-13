/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * The host side of Husk's audio output, for the copy of src/translation-layer/ this app builds.
 *
 * husk-tl-sound.c writes its mixed PCM to `tl_cocos_audio_hook`, and `tl_audio_install()` picks the writer; in Husk
 * both live in src/translation-layer-next/husk-tl-audio.c, which also drags in the -next module's bionic/cocos
 * headers. This file is that writer on its own: an AudioQueue ring, blocking when full so it paces the guest's
 * mixer, exactly as the original does (see Husk's husk-tl-audio.c, GPL-2.0-or-later).
 */
#include <AudioToolbox/AudioToolbox.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define NBUF 3
#define FRAMES_PER_BUF 1024
#define RING_FRAMES 8192

void tl_log_line(const char *fmt, ...);

void (*tl_cocos_audio_hook)(const int16_t *samples, int frames, int channels, int rate);

static struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    AudioQueueRef q;
    AudioQueueBufferRef bufs[NBUF];
    int rate, channels;
    int16_t *ring;
    size_t head, count;
    bool paused, failed;
} A = { .mu = PTHREAD_MUTEX_INITIALIZER, .cv = PTHREAD_COND_INITIALIZER };

static void on_buffer(void *user, AudioQueueRef q, AudioQueueBufferRef b)
{
    (void)user;
    int16_t *out = b->mAudioData;
    size_t want = FRAMES_PER_BUF, ch = (size_t)A.channels;
    pthread_mutex_lock(&A.mu);
    size_t take = A.paused ? 0 : (A.count < want ? A.count : want);
    for (size_t i = 0; i < take; i++)
        for (size_t c = 0; c < ch; c++) out[i * ch + c] = A.ring[((A.head + i) % RING_FRAMES) * ch + c];
    A.head = (A.head + take) % RING_FRAMES;
    A.count -= take;
    pthread_cond_broadcast(&A.cv);
    pthread_mutex_unlock(&A.mu);
    if (take < want) memset(out + take * ch, 0, (want - take) * ch * sizeof(int16_t));
    b->mAudioDataByteSize = (UInt32)(want * ch * sizeof(int16_t));
    AudioQueueEnqueueBuffer(q, b, 0, NULL);
}

static bool open_queue(int rate, int channels)
{
    AudioStreamBasicDescription f = { 0 };
    f.mSampleRate = rate; f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    f.mBitsPerChannel = 16; f.mChannelsPerFrame = (UInt32)channels; f.mFramesPerPacket = 1;
    f.mBytesPerFrame = f.mBytesPerPacket = (UInt32)(channels * 2);
    OSStatus st = AudioQueueNewOutput(&f, on_buffer, NULL, NULL, NULL, 0, &A.q);
    if (st != noErr) { tl_log_line("audio: AudioQueueNewOutput failed (%d)", (int)st); return false; }
    A.ring = calloc((size_t)RING_FRAMES * (size_t)channels, sizeof(int16_t));
    if (!A.ring) { tl_log_line("audio: no room for the ring"); return false; }
    A.rate = rate; A.channels = channels;
    for (int i = 0; i < NBUF; i++) {
        AudioQueueAllocateBuffer(A.q, FRAMES_PER_BUF * (UInt32)channels * 2, &A.bufs[i]);
        memset(A.bufs[i]->mAudioData, 0, FRAMES_PER_BUF * (size_t)channels * 2);
        A.bufs[i]->mAudioDataByteSize = FRAMES_PER_BUF * (UInt32)channels * 2;
        AudioQueueEnqueueBuffer(A.q, A.bufs[i], 0, NULL);
    }
    st = AudioQueueStart(A.q, NULL);
    if (st != noErr) { tl_log_line("audio: AudioQueueStart failed (%d)", (int)st); return false; }
    tl_log_line("audio: output running, %d Hz, %d channel(s)", rate, channels);
    return true;
}

static void sleep_for(int frames, int rate)
{
    if (frames <= 0 || rate <= 0) return;
    struct timespec ts = { 0, (long)((double)frames * 1e9 / rate) };
    nanosleep(&ts, NULL);
}

static void ring_write(const int16_t *samples, int frames, int channels, int rate)
{
    pthread_mutex_lock(&A.mu);
    if (!A.q && !A.failed) { if (!open_queue(rate, channels)) A.failed = true; }
    if (A.failed || channels != A.channels) { pthread_mutex_unlock(&A.mu); sleep_for(frames, rate); return; }
    int done = 0;
    while (done < frames) {
        while (A.count >= RING_FRAMES || A.paused) pthread_cond_wait(&A.cv, &A.mu);
        size_t room = RING_FRAMES - A.count, n = (size_t)(frames - done) < room ? (size_t)(frames - done) : room;
        size_t tail = (A.head + A.count) % RING_FRAMES;
        for (size_t i = 0; i < n; i++)
            memcpy(&A.ring[((tail + i) % RING_FRAMES) * (size_t)channels],
                   &samples[(size_t)(done + (int)i) * (size_t)channels], (size_t)channels * sizeof(int16_t));
        A.count += n;
        done += (int)n;
    }
    pthread_mutex_unlock(&A.mu);
}

/* A game mixing at a low rate is played at twice that: 24 kHz becomes 48 kHz, the only rates iOS plays well. */
static void host_write(const int16_t *samples, int frames, int channels, int rate)
{
    if (rate > 0 && rate * 2 <= 48000 && channels > 0 && channels <= 2 && frames > 0) {
        static int16_t prev[2];
        static bool have_prev;
        int16_t *up = malloc((size_t)frames * 2 * (size_t)channels * sizeof(int16_t));
        if (up) {
            for (int f = 0; f < frames; f++)
                for (int c = 0; c < channels; c++) {
                    int16_t cur = samples[(size_t)f * channels + c];
                    int16_t before = f > 0 ? samples[(size_t)(f - 1) * channels + c] : (have_prev ? prev[c] : cur);
                    up[(size_t)(2 * f) * channels + c] = (int16_t)(((int)before + cur) / 2);
                    up[(size_t)(2 * f + 1) * channels + c] = cur;
                }
            for (int c = 0; c < channels; c++) prev[c] = samples[(size_t)(frames - 1) * channels + c];
            have_prev = true;
            ring_write(up, frames * 2, channels, rate * 2);
            free(up);
            return;
        }
    }
    ring_write(samples, frames, channels, rate);
}

static void muted_write(const int16_t *samples, int frames, int channels, int rate)
{
    (void)samples;
    (void)channels;
    sleep_for(frames, rate);
}

void tl_audio_install(void)
{
    tl_cocos_audio_hook = getenv("TL_AUDIO_MUTE") ? muted_write : host_write;
}

void tl_audio_set_paused(bool paused)
{
    pthread_mutex_lock(&A.mu);
    A.paused = paused;
    if (A.q) { if (paused) AudioQueuePause(A.q); else AudioQueueStart(A.q, NULL); }
    pthread_cond_broadcast(&A.cv);
    pthread_mutex_unlock(&A.mu);
}

/* Husk's src/translation-layer-next/husk-tl-xmem.c gives this when no QEMU holds the JIT region ("No QEMU, no limit").
 * This app has no QEMU, so nothing limits the reservation. */
bool tl_jit_reserve_bottom(size_t end)
{
    (void)end;
    return true;
}
