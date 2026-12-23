# How we would like reports written

- One root cause to a report. If it shows in several places, list them in the one report.
- Title: the module, then what an attacker gets. `executor: a role reads rows its filter excludes through order_by`.
- At most a page, in this order: what an attacker gets; who they must be (nobody, a signed-in role, a tenant's
  user); the settings and metadata needed; steps; the cause, as `file:line`; the commit scanned.
- Steps that start from `.oss-scanner/lab.sh start` where possible: the exact request, the answer received,
  and the answer that should have come.
- If the lab's metadata cannot show it, give the smallest metadata and SQL that do.
- For a crash, the panic message and stack trace, cut to our own frames.
- Say plainly what was run and what was only read in the code.
- Plain sentences. No general advice, and no list of what was found to be fine.
