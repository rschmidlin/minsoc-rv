
/**
 * Enables/disables performance counters.  This effects mcycle and minstret as
 * well as the mhpmcounterN counters.
 *
 * @param enable if non-zero enables, otherwise disables
 */
static inline void pcount_enable(int enable) {
  // Note cycle is disabled with everything else
  unsigned int inhibit_val = enable ? 0x0 : 0xFFFFFFFF;
  // CSR 0x320 was called `mucounteren` in the privileged spec v1.9.1, it was
  // then dropped in v1.10, and then re-added in v1.11 with the name
  // `mcountinhibit`. Unfortunately, the version of binutils we use only allows
  // the old name, and LLVM only supports the new name (though this is changed
  // on trunk to support both), so we use the numeric value here for maximum
  // compatibility.
  asm volatile("csrw  0x320, %0\n" : : "r"(inhibit_val));
}

/**
 * Enables/disables the instruction cache. This has no effect on Ibex
 * configurations that do not have an instruction cache and in particular is
 * safe to execute on those configurations.
 *
 * @param enable if non-zero enables, otherwise disables
 */
static inline void icache_enable(int enable) {
  if (enable) {
    // Set icache enable bit in CPUCTRLSTS
    asm volatile("csrs 0x7c0, 1");
  } else {
    // Clear icache enable bit in CPUCTRLSTS
    asm volatile("csrc 0x7c0, 1");
  }
}

/**
 * Resets all performance counters.  This effects mcycle and minstret as well
 * as the mhpmcounterN counters.
 */
void pcount_reset();
