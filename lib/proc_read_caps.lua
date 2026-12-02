-- /lib/proc_read_caps.lua | Single source of truth for protected procfs reads.
return {
    ["/proc/kmsg"] = "log_read",
    ["/proc/procs"] = "proc_inspect",
    ["/proc/stats"] = "monitor_read",
    ["/proc/resources"] = "monitor_read",
    ["/proc/ipc"] = "monitor_read",
    ["/proc/quotas"] = "monitor_read",
    ["/proc/metrics"] = "monitor_read",
    ["/proc/sched"] = "monitor_read",
    ["/proc/locks"] = "monitor_read",
    ["/proc/claims"] = "monitor_read",
    ["/proc/recovery"] = "monitor_read",
    ["/proc/hardware"] = "monitor_read",
}
