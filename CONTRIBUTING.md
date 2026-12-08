# Contributing

Bug reports and pull requests are welcome.

## AI-assisted contributions

This project was itself written with AI assistance, and AI-assisted contributions are fine.
Untested ones are not. Whoever opens the pull request is responsible for it, whatever wrote it.

Every pull request must have been **run by you, on a real Mac, against a real Home Assistant
instance**, and must say so. In the description, include:

- what you tested and how (for example "added a SwitchBot Bot through the proxy and toggled it
  ten times");
- the macOS version, the Mac model, and the Home Assistant version;
- for anything touching Bluetooth behaviour, the device(s) you tested with and the relevant
  lines of `~/Library/Logs/MacBluetoothProxy.log`;
- whether AI tools were used. This is for context only and does not count against the change.

"It compiles" and "the model says it works" are not testing. `--simulate` is useful for protocol
work, but it does not exercise Bluetooth, so it is not enough on its own for changes to scanning
or connections.

Pull requests without this are closed without review. So are ones where the author cannot
explain the change or answer questions about it.

## Practical notes

- Build and install with `./install.sh`; see the README for the layout of the source.
- Keep the project free of dependencies beyond the macOS SDK.
- Private API use is expected here. Say which macOS versions you checked it on.
- Do not include real MAC addresses, encryption keys or hostnames in code, logs or issues.
