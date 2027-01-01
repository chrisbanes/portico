// The release check's own click.
function run(argv) {
  const app = Application("System Events").processes.byName(argv[0])
  for (const bar of app.menuBars()) for (const item of bar.menuBarItems()) {
    let sub = null
    try { sub = item.attributes.byName("AXSubrole").value() } catch (_) {}
    if (sub === "AXMenuExtra") { item.click(); return "System Events clicked" }
  }
  return "no menu bar item"
}
