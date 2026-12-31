# vcf-storage-perf-tests

vcf-storage-perf-tests is a set of Bash scripts that benchmark storage on a VMware Cloud Foundation (VCF) instance on IBM Cloud Classic. It creates test virtual machines on each vSAN storage policy and each NFS Endurance tier, runs fio workloads in them, and writes reports in HTML, Markdown and CSV that compare the results.

It is not an IBM product. It is not supported by IBM or by VMware. It is the work of one author, who publishes it as source code under the Apache-2.0 licence.

## Terms used in this page

- **VCF:** VMware Cloud Foundation, the VMware software bundle that IBM Cloud Classic deploys for you.
- **vSAN:** VMware storage that pools the local disks of the ESXi hosts. A storage policy sets the RAID level and the number of failures to tolerate.
- **NFS Endurance:** IBM Cloud file storage that offers a fixed number of IOPS per GB.
- **fio:** the flexible I/O tester that makes the storage workload inside each test virtual machine.
- **govc:** the command-line client for vCenter that creates and removes the test virtual machines.
- **NSX-T:** VMware network virtualization. The scripts create an overlay segment with DHCP for the test virtual machines.

## Status

This is finished lab work, checked on 28 December 2026. The example reports are from February and May 2026, and the vSAN environment they came from has since been removed.

- The scripts have been run on one VCF instance on IBM Cloud Classic that has four ESXi hosts, vSAN ESA and three NFS Endurance shares. The example reports in `example/` come from those runs.
- They have no release, no version number and no tests of their own. Read a script before you run it: it creates and deletes virtual machines and NSX-T objects in your instance.
- There is no support and no service level.

## Requirements

- A VCF instance with vCenter and NSX-T Manager, and an account that can create virtual machines, folders and NSX-T segments.
- A macOS workstation (the scripts use `hdiutil`) with bash 4.4 or later, `govc`, `jq`, `curl`, `qemu-img`, `python3` and `ssh`. The `openpyxl` Python module is needed only for the XLSX report.
- Optional: an IBM Cloud API key, so that the scripts can detect the IOPS tier of each NFS Endurance share.

## Build

There is nothing to build. The pipeline is a set of shell scripts.

## Install and use

```bash
git clone https://github.com/commsology/vcf-storage-perf-tests.git
cd vcf-storage-perf-tests
cp .env.example .env
```

`.env.example` is a hidden file; use `ls -a` to see it. Edit `.env` and set the vCenter settings, all nine NSX-T settings that start with `NSX_` in the required section, and `NSX_SNAT_IP` if the test subnet has no outbound internet access. You can write `NSX_MANAGER_URL` with or without `https://`. Never commit `.env`.

Run a quick smoke test, then read the report in `results/latest/`:

```bash
./run-all.sh --quick
```

`./run-all.sh --rank` runs the workloads that feed the weighted ranking, and `./run-all.sh --scale-test --pool <policy>` finds how many virtual machines one pool carries before latency breaks the limit. `./07-cleanup.sh` removes the test virtual machines. **`./07-cleanup.sh --all` and `./run-all.sh --cleanup-all` destroy every virtual machine in the `GOVC_FOLDER` folder**, not only the test machines. `./run-all.sh --help` lists every option.

## Documentation

The guide, the example report and a six-page series on connecting VCF on IBM Cloud Classic to Transit Gateway are at <https://www.commsology.com/guides/vcf-storage-perf-tests/>. The same files are in this repository: `example/` holds the example reports and `docs/vcf-tgw/` holds the series.

## Contributions

This repository is published from a private source repository, and each publish replaces its files. Pull requests and issues are not accepted here. To contact the author, use the contact details on <https://www.commsology.com>.
