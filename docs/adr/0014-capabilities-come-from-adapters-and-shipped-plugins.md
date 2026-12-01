# Disk capabilities come from the adapter and the shipped plugins

`Fil.Disk` answers what a disk can do (whether it's read-only, who enforces the binding of a signed upload) from its
adapter's optional callbacks and from the plugins `Fil` ships, found by their callback. A plugin of your own can't
declare a capability, because plugins have no behaviour and every way to declare one without it adds API for a rare
case. A plugin that refuses `:rm` makes a move across disks fail after the copy, and `Fil.Plugin.ReadOnly` is the way to
refuse writes on a whole disk.

## Considered options

- An operation such as `:capabilities` that runs through the plugins, answered by the adapter and changed by each
  plugin on the way back. It covers plugins of your own, but its name is outside `File`'s vocabulary and every call to
  `Fil.Plug` or `Fil.LiveView` would run the plugins and emit a telemetry span.
- A reserved option every plugin entry may carry (`capabilities: [read_only: true]`), which `Fil.attach/4` and
  `Fil.disk/1` would take out of the plugin's own options.
