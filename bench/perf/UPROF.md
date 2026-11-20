# AMD uProf on the lab nodes

1. Download the Linux `.deb` for AMD uProf from AMD's developer site (it needs a login/EULA, so it can't be fetched by Ansible).
2. Copy and install on the agent node:
   ```bash
   scp amduprof_*.deb ubuntu@<agent-ip>:/tmp/
   ssh ubuntu@<agent-ip> 'sudo apt install -y /tmp/amduprof_*.deb'
   ```
3. Verify: `/opt/AMDuProf/bin/AMDuProfCLI info --system`
4. Check the exact CLI flags against the installed version's `AMDuProfCLI collect --help` — `uprof-collect.sh` uses `--config tbp`.

## What to expect on a cloud VM

- Time-based profiling (`tbp`) works without hardware counters: shows which functions use the CPU time.
- Event-based / IBS configs need PMU access that GCP VMs may not expose. If `check-counters.sh` shows `[NO ]`
  for the events you need, write that limitation in the report instead of guessing.
- For full PMU access you would need a bare-metal instance — out of scope for this lab's budget.
