# core_period_ns is set by the timing runner.
create_clock -name core_clock -period $core_period_ns [get_ports {clock}]
derive_clock_uncertainty

# No board-level timing contract: measure only synchronous internal paths.
set_false_path -from [remove_from_collection [all_inputs] [get_ports {clock}]]
set_false_path -to [all_outputs]
