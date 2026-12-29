#include <stdint.h>

volatile uint32_t tohost;

#define LABEL(name) __asm__ volatile (".global " #name "\n" #name ": nop" ::: "memory")
#define FENCE() __asm__ volatile ("fence rw,rw" ::: "memory")

#if defined(STARTUP) || defined(RENDER)
enum { WORDS = 16384 };
static uint32_t source[WORDS] __attribute__((aligned(16)));
static uint32_t dest[WORDS] __attribute__((aligned(16)));

static uint32_t pattern(uint32_t i)
{
   return i * 0x9e3779b9u + 1;
}

static void copy_words(volatile uint32_t *to, const volatile uint32_t *from)
{
   for (unsigned i = 0; i < WORDS; i += 4) {
      uint32_t a = from[i], b = from[i + 1], c = from[i + 2], d = from[i + 3];
      to[i] = a;
      to[i + 1] = b;
      to[i + 2] = c;
      to[i + 3] = d;
   }
}
#endif

#if defined(MMIO) || defined(MEMSET)
enum { WORDS = 1024 };
static uint32_t buffer[WORDS] __attribute__((aligned(16)));
#endif

#ifdef SV32
#ifndef SV32_PAGES
#define SV32_PAGES 24
#endif
enum { PAGES = SV32_PAGES, PAGE_WORDS = 1024, CHASES = 768 };
static uint32_t root[1024] __attribute__((aligned(4096)));
static uint32_t leaves[1024] __attribute__((aligned(4096)));
static uint32_t pages[PAGES * PAGE_WORDS] __attribute__((aligned(4096)));

static void start_sv32(void)
{
   root[0] = 0xcf;  // Identity-map code, stack, and host mailbox with a superpage.
   root[256] = ((uintptr_t)leaves >> 2) | 1u;
   for (unsigned i = 0; i < PAGES; ++i) {
      pages[i * PAGE_WORDS] = (i + 5) % PAGES;
      leaves[i] = ((uintptr_t)&pages[i * PAGE_WORDS] >> 2) | 0xc7;
   }
   uint32_t satp = 0x80000000u | ((uintptr_t)root >> 12);
   __asm__ volatile ("fence rw,rw\n"
                     "csrw satp, %0\n"
                     "sfence.vma\n"
                     "li t0, 0x800\n"
                     "csrw mstatus, t0\n"
                     "la t0, 1f\n"
                     "csrw mepc, t0\n"
                     "mret\n1:" :: "r"(satp) : "t0", "memory");
}
#endif

int main(void)
{
#ifdef STARTUP
   for (unsigned i = 0; i < WORDS; ++i)
      source[i] = pattern(i);
   FENCE();
   LABEL(bench_start);
   copy_words(dest, source);
   uint32_t total = 0;
   for (unsigned i = 0; i < WORDS; ++i)
      total += ((volatile uint32_t *)dest)[(i * 109u) & (WORDS - 1)];
   FENCE();
   LABEL(bench_end);
   uint32_t expected = 0;
   for (unsigned i = 0; i < WORDS; ++i)
      expected += pattern(i);
   return total != expected;
#elif defined(RENDER)
   LABEL(bench_start);
   for (unsigned x = 0; x < 128; ++x) {
      for (unsigned y = 0; y < 128; ++y) {
         unsigned i = y * 128 + x;
         ((volatile uint32_t *)source)[i] = pattern(i);
      }
   }
   copy_words(dest, source);
   FENCE();
   LABEL(bench_end);
   for (unsigned i = 0; i < WORDS; ++i)
      if (dest[i] != pattern(i))
         return 1;
   return 0;
#elif defined(SV32)
   start_sv32();
   const volatile uint32_t *alias = (const volatile uint32_t *)0x40000000u;
   unsigned index = 0, sum = 0;
   LABEL(bench_start);
   for (unsigned i = 0; i < CHASES; ++i) {
      index = alias[index * PAGE_WORDS];
      sum += index;
   }
   LABEL(bench_end);
   return index != 0 || sum != (PAGES - 1) * CHASES / 2;
#elif defined(MMIO)
   // Timer polling mixed with cached loads and stores (uncached serial loads).
   const volatile uint32_t *timer = (const volatile uint32_t *)0x00100000u;
   volatile uint32_t *data = buffer;
   uint32_t previous = *timer, monotonic = 1;
   LABEL(bench_start);
   for (unsigned i = 0; i < 4096; ++i) {
      uint32_t now = *timer;
      monotonic &= now > previous;
      previous = now;
      data[i & (WORDS - 1)] = now + data[(i + 1) & (WORDS - 1)];
   }
   LABEL(bench_end);
   return !monotonic;
#elif defined(MEMSET)
   // Store bursts to an L1-resident buffer (the store buffer drain on hits).
   for (unsigned i = 0; i < WORDS; ++i)
      ((volatile uint32_t *)buffer)[i] = 0;
   FENCE();
   LABEL(bench_start);
   for (unsigned pass = 1; pass <= 16; ++pass) {
      volatile uint32_t *to = buffer;
      for (unsigned i = 0; i < WORDS; i += 4) {
         to[i] = pass;
         to[i + 1] = pass;
         to[i + 2] = pass;
         to[i + 3] = pass;
      }
   }
   FENCE();
   LABEL(bench_end);
   for (unsigned i = 0; i < WORDS; ++i)
      if (buffer[i] != 16)
         return 1;
   return 0;
#else
#error Select a memory benchmark
#endif
}
