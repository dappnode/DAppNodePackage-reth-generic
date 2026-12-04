# Reth Dappnode package

[Reth github](https://github.com/paradigmxyz/DappnodePackage-reth)

Dappnode Package for execution client Reth in Ethereum mainnet.

## Node status report

The package reports what Reth is doing (snapshot download, pipeline stage and its progress, waiting for a consensus client) through its Docker healthcheck, which the Dappnode dashboard reads. The script is [`reth/node-status.sh`](reth/node-status.sh), installed as `/usr/local/bin/node-status`; its tests are in [`test/node_status_test.sh`](test/node_status_test.sh) (`sh test/node_status_test.sh`, with `dappnode/staker-package-scripts` checked out next to this repository).

## License

This project is licensed under the GNU General Public License v3.0 - see the [LICENSE](LICENSE) file for details
