#include "coremark.h"
#include <errno.h>
#include <sys/types.h>

#if defined(VALIDATION_RUN)
volatile ee_s32 seed1_volatile = 0x3415;
volatile ee_s32 seed2_volatile = 0x3415;
#else
volatile ee_s32 seed1_volatile = 0;
volatile ee_s32 seed2_volatile = 0;
#endif
volatile ee_s32 seed3_volatile = 0x66;
volatile ee_s32 seed4_volatile = ITERATIONS;
volatile ee_s32 seed5_volatile = 0;
ee_u32 default_num_contexts = 1;

volatile uint32_t tohost;
volatile uint32_t console;
static CORE_TICKS start_ticks, stop_ticks;

static CORE_TICKS read_ticks(void)
{
   CORE_TICKS ticks;
   __asm__ volatile ("rdtime %0" : "=r"(ticks) : : "memory");
   return ticks;
}

void start_time(void) { start_ticks = read_ticks(); }
void stop_time(void) { stop_ticks = read_ticks(); }
CORE_TICKS get_time(void) { return stop_ticks - start_ticks; }
secs_ret time_in_secs(CORE_TICKS ticks) { return (secs_ret)ticks / CLOCK_HZ; }

ssize_t _write(int fd, const void *buffer, size_t size)
{
   const unsigned char *bytes = buffer;
   if (fd != 1 && fd != 2)
      return -1;
   for (size_t i = 0; i < size; i++)
      console = bytes[i];
   return size;
}

void *_sbrk(ptrdiff_t increment)
{
   extern char __bss_end[], __stack_top[];
   static uintptr_t current;
   const uintptr_t base = ((uintptr_t)__bss_end + 15u) & ~(uintptr_t)15u;
   const uintptr_t limit = (uintptr_t)__stack_top - 16384u;
   if (!current)
      current = base;
   uintptr_t next = current + increment;
   if (next < base || next > limit) {
      errno = ENOMEM;
      return (void *)-1;
   }
   void *previous = (void *)current;
   current = next;
   return previous;
}

void portable_init(core_portable *p, int *argc, char *argv[])
{
   (void)argc;
   (void)argv;
   setvbuf(stdout, NULL, _IONBF, 0);
   p->portable_id = 1;
}

void portable_fini(core_portable *p)
{
   p->portable_id = 0;
}
