# Compare vSAN and NFS storage performance on VCF

Fio results for each vSAN policy and NFS Endurance tier in this run: test setup, IOPS and throughput per workload, and a weighted ranking of the targets.

## Terms used in this report

- **Storage target**: one vSAN storage policy or one NFS Endurance datastore that a test VM writes to.
- **IOPS**: input/output operations per second.
- **Latency**: the time one operation takes, in milliseconds. A lower value is faster.
- **p99 latency**: the latency that 99 percent of operations beat.
- **Composite score**: a weighted combination of the per-workload results, used for the ranking.

![Test VMs run fio against seven storage targets: four vSAN policies and three NFS Endurance tiers](../docs/images/vcs-report-targets.drawio.svg)

[Download the diagram](../docs/images/vcs-report-targets.drawio.svg). Bold items are what the run created: one test VM per storage target. Grey items exist already.

## Test Configuration

| Parameter | Value |
| --- | --- |
| Total Results | 42 |
| Storage Targets | 7 |
| FIO Profiles | mixed-70-30.fio,random-rw.fio,sequential-rw.fio |
| Block Sizes | 1m,4k |
| Disk Sizes (GB) | 50,150 |
| Concurrency Levels | 1 |

## Test Environment

| Property | Value |
| --- | --- |
| vCenter | VMware vCenter Server 8.0.3 (build 24853646) |
| Cluster | vsan-cluster |
| Hosts | 4 |
| ESXi |  |
| Server |   |
| CPU |  (0C/0T) |
| RAM | 0 GB |
| vSAN ESA | true |
| vSAN Datastores | vsanDatastore (14300 GB) |
| NFS Datastores | workload_share_x1Ydq (2000 GB), workload_share_3HQ5c (2000 GB), workload_share_J7hfh (2000 GB) |
| Test VM | medium (4 vCPU, 8192 MB) |
| fio Runtime | 120s |
| fio IO Depth | 32 |
| fio File Size | 4G |

## Storage Targets

| Target | Type | Description |
| --- | --- | --- |
| raid1-ftt1 | vSAN RAID-1 | Mirrored writes across 3+ hosts, 2x storage overhead |
| raid1-ftt1-thick | vSAN RAID-1 | Mirrored writes across 3+ hosts, 2x storage overhead |
| raid5-ftt1 | vSAN RAID-5 | Erasure coding (3+1), ~33% storage overhead |
| raid5-ftt1-alt | vSAN RAID-5 | Erasure coding (3+1), ~33% storage overhead |
| workload-share-3hq5c | NFS Endurance | IBM Cloud File Storage (NFS) — 4 IOPS/GB |
| workload-share-j7hfh | NFS Endurance | IBM Cloud File Storage (NFS) — 10 IOPS/GB |
| workload-share-x1ydq | NFS Endurance | IBM Cloud File Storage (NFS) — 2 IOPS/GB |

## Random 4K I/O Performance

| Target | Disk GB | Jobs | Read IOPS | Write IOPS | Read Lat (ms) | Write Lat (ms) |
| --- | --- | --- | --- | --- | --- | --- |
| raid1-ftt1 | 150 | 1 | 73589 | 7262 | 0.22 | 2.18 |
| raid1-ftt1 | 50 | 1 | 3705 | 2593 | 4.32 | 6.13 |
| raid1-ftt1-thick | 150 | 1 | 74210 | 7368 | 0.21 | 2.14 |
| raid1-ftt1-thick | 50 | 1 | 39731 | 6433 | 0.40 | 2.46 |
| raid5-ftt1 | 150 | 1 | 62864 | 6497 | 0.25 | 2.43 |
| raid5-ftt1 | 50 | 1 | 10601 | 4022 | 1.51 | 3.93 |
| raid5-ftt1-alt | 150 | 1 | 65439 | 6051 | 0.24 | 2.61 |
| raid5-ftt1-alt | 50 | 1 | 12238 | 3038 | 1.31 | 5.20 |
| workload-share-3hq5c | 150 | 1 | 8183 | 6562 | 1.95 | 2.42 |
| workload-share-3hq5c | 50 | 1 | 3027 | 3273 | 5.28 | 4.86 |
| workload-share-j7hfh | 150 | 1 | 18039 | 7629 | 0.89 | 2.08 |
| workload-share-j7hfh | 50 | 1 | 6124 | 7688 | 2.61 | 2.06 |
| workload-share-x1ydq | 150 | 1 | 4087 | 3584 | 3.91 | 4.44 |
| workload-share-x1ydq | 50 | 1 | 1670 | 2462 | 9.57 | 6.46 |

## Sequential 1M Throughput

| Target | Disk GB | Jobs | Read MiB/s | Write MiB/s | Read Lat (ms) | Write Lat (ms) |
| --- | --- | --- | --- | --- | --- | --- |
| raid1-ftt1 | 150 | 1 | 842.7 | 380.3 | 18.97 | 41.99 |
| raid1-ftt1 | 50 | 1 | 764.4 | 409.3 | 20.91 | 39.03 |
| raid1-ftt1-thick | 150 | 1 | 847.7 | 381.9 | 18.86 | 41.84 |
| raid1-ftt1-thick | 50 | 1 | 828.7 | 373.7 | 19.29 | 42.75 |
| raid5-ftt1 | 150 | 1 | 1088.1 | 600.2 | 14.68 | 26.59 |
| raid5-ftt1 | 50 | 1 | 1419.9 | 598.5 | 11.25 | 26.78 |
| raid5-ftt1-alt | 150 | 1 | 1193.6 | 536.3 | 13.38 | 29.79 |
| raid5-ftt1-alt | 50 | 1 | 1142.7 | 550.3 | 14.03 | 29.02 |
| workload-share-3hq5c | 150 | 1 | 498.3 | 500.7 | 32.09 | 31.88 |
| workload-share-3hq5c | 50 | 1 | 149.4 | 280.2 | 107.26 | 57.03 |
| workload-share-j7hfh | 150 | 1 | 991.7 | 1071.6 | 16.12 | 14.87 |
| workload-share-j7hfh | 50 | 1 | 538.3 | 715.0 | 29.70 | 22.33 |
| workload-share-x1ydq | 150 | 1 | 250.9 | 251.4 | 63.78 | 63.61 |
| workload-share-x1ydq | 50 | 1 | 49.0 | 110.1 | 327.44 | 145.54 |

## All Results by Storage Target

### vSAN RAID-1 (raid1-ftt1)

| Profile | Block Size | Disk GB | Jobs | Read IOPS | Write IOPS | Read BW KB/s | Write BW KB/s | Read Lat us | Write Lat us |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| mixed-70-30.fio | 4k | 150 | 1 | 16379 | 7018 | 65517 | 28073 | 1403.11 | 1269.81 |
| mixed-70-30.fio | 4k | 50 | 1 | 1194 | 508 | 4778 | 2035 | 21813.85 | 11662.99 |
| random-rw.fio | 4k | 150 | 1 | 73589 | 7262 | 294358 | 29053 | 215.45 | 2181.37 |
| random-rw.fio | 4k | 50 | 1 | 3705 | 2593 | 14823 | 10374 | 4315.99 | 6130.03 |
| sequential-rw.fio | 1m | 150 | 1 | 842 | 379 | 862909 | 389477 | 18966.48 | 41988.42 |
| sequential-rw.fio | 1m | 50 | 1 | 763 | 408 | 782761 | 419141 | 20914.51 | 39029.42 |

### vSAN RAID-1 (raid1-ftt1-thick)

| Profile | Block Size | Disk GB | Jobs | Read IOPS | Write IOPS | Read BW KB/s | Write BW KB/s | Read Lat us | Write Lat us |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| mixed-70-30.fio | 4k | 150 | 1 | 15762 | 6753 | 63050 | 27013 | 1410.21 | 1428.96 |
| mixed-70-30.fio | 4k | 50 | 1 | 12555 | 5387 | 50223 | 21549 | 1820.58 | 1681.09 |
| random-rw.fio | 4k | 150 | 1 | 74210 | 7368 | 296844 | 29475 | 213.59 | 2143.54 |
| random-rw.fio | 4k | 50 | 1 | 39731 | 6433 | 158927 | 25735 | 400.78 | 2456.72 |
| sequential-rw.fio | 1m | 150 | 1 | 847 | 381 | 867997 | 391066 | 18857.76 | 41844.26 |
| sequential-rw.fio | 1m | 50 | 1 | 828 | 373 | 848639 | 382691 | 19285.65 | 42751.67 |

### vSAN RAID-5 (raid5-ftt1)

| Profile | Block Size | Disk GB | Jobs | Read IOPS | Write IOPS | Read BW KB/s | Write BW KB/s | Read Lat us | Write Lat us |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| mixed-70-30.fio | 4k | 150 | 1 | 16134 | 6915 | 64538 | 27664 | 934.68 | 2427.21 |
| mixed-70-30.fio | 4k | 50 | 1 | 2466 | 1060 | 9868 | 4242 | 6272.47 | 15558.8 |
| random-rw.fio | 4k | 150 | 1 | 62864 | 6497 | 251459 | 25990 | 252.52 | 2426.4 |
| random-rw.fio | 4k | 50 | 1 | 10601 | 4022 | 42407 | 16090 | 1507.2 | 3926.94 |
| sequential-rw.fio | 1m | 150 | 1 | 1087 | 599 | 1114222 | 614608 | 14684.1 | 26592.11 |
| sequential-rw.fio | 1m | 50 | 1 | 1419 | 597 | 1453965 | 612844 | 11250.86 | 26784.4 |

### vSAN RAID-5 (raid5-ftt1-alt)

| Profile | Block Size | Disk GB | Jobs | Read IOPS | Write IOPS | Read BW KB/s | Write BW KB/s | Read Lat us | Write Lat us |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| mixed-70-30.fio | 4k | 150 | 1 | 16469 | 7058 | 65879 | 28236 | 910.39 | 2394.06 |
| mixed-70-30.fio | 4k | 50 | 1 | 5868 | 2521 | 23475 | 10087 | 2568.46 | 6693.64 |
| random-rw.fio | 4k | 150 | 1 | 65439 | 6051 | 261759 | 24206 | 242.48 | 2612.76 |
| random-rw.fio | 4k | 50 | 1 | 12238 | 3038 | 48954 | 12155 | 1305.61 | 5200.69 |
| sequential-rw.fio | 1m | 150 | 1 | 1193 | 535 | 1222278 | 549156 | 13384.55 | 29790.63 |
| sequential-rw.fio | 1m | 50 | 1 | 1142 | 549 | 1170098 | 563460 | 14030.28 | 29016.09 |

### NFS Endurance (workload-share-3hq5c)

| Profile | Block Size | Disk GB | Jobs | Read IOPS | Write IOPS | Read BW KB/s | Write BW KB/s | Read Lat us | Write Lat us |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| mixed-70-30.fio | 4k | 150 | 1 | 5720 | 2461 | 22885 | 9844 | 3887.64 | 3950.26 |
| mixed-70-30.fio | 4k | 50 | 1 | 1977 | 847 | 7910 | 3392 | 11331.35 | 11294.04 |
| random-rw.fio | 4k | 150 | 1 | 8183 | 6562 | 32736 | 26251 | 1953.18 | 2416.48 |
| random-rw.fio | 4k | 50 | 1 | 3027 | 3273 | 12113 | 13094 | 5281.18 | 4857.4 |
| sequential-rw.fio | 1m | 150 | 1 | 497 | 500 | 510218 | 512733 | 32087.91 | 31878.63 |
| sequential-rw.fio | 1m | 50 | 1 | 148 | 279 | 152974 | 286875 | 107264.83 | 57034.98 |

### NFS Endurance (workload-share-j7hfh)

| Profile | Block Size | Disk GB | Jobs | Read IOPS | Write IOPS | Read BW KB/s | Write BW KB/s | Read Lat us | Write Lat us |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| mixed-70-30.fio | 4k | 150 | 1 | 7669 | 3294 | 30679 | 13179 | 2892.58 | 2964.2 |
| mixed-70-30.fio | 4k | 50 | 1 | 4069 | 1751 | 16280 | 7006 | 5604.86 | 5232.59 |
| random-rw.fio | 4k | 150 | 1 | 18039 | 7629 | 72159 | 30521 | 885.02 | 2077.95 |
| random-rw.fio | 4k | 50 | 1 | 6124 | 7688 | 24498 | 30757 | 2610.52 | 2059.47 |
| sequential-rw.fio | 1m | 150 | 1 | 991 | 1071 | 1015522 | 1097301 | 16117.24 | 14874.01 |
| sequential-rw.fio | 1m | 50 | 1 | 537 | 714 | 551195 | 732110 | 29702.85 | 22333.43 |

### NFS Endurance (workload-share-x1ydq)

| Profile | Block Size | Disk GB | Jobs | Read IOPS | Write IOPS | Read BW KB/s | Write BW KB/s | Read Lat us | Write Lat us |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| mixed-70-30.fio | 4k | 150 | 1 | 2857 | 1229 | 11430 | 4918 | 7817.23 | 7845.85 |
| mixed-70-30.fio | 4k | 50 | 1 | 1111 | 473 | 4448 | 1894 | 20163.82 | 20200.21 |
| random-rw.fio | 4k | 150 | 1 | 4087 | 3584 | 16350 | 14338 | 3911.94 | 4439.08 |
| random-rw.fio | 4k | 50 | 1 | 1670 | 2462 | 6685 | 9853 | 9571.44 | 6464.45 |
| sequential-rw.fio | 1m | 150 | 1 | 250 | 250 | 256949 | 257473 | 63779.4 | 63614.79 |
| sequential-rw.fio | 1m | 50 | 1 | 48 | 109 | 50144 | 112737 | 327435.32 | 145537.22 |

## Performance Rankings

Weighted composite score — best performer = 100. Weights: Random IOPS 40%, Sequential BW 30%, Mixed IOPS 20%, p99 Latency 10%.

### Overall Composite Score

| Rank | Target | Type | Random IOPS (40%) | Seq BW (30%) | Mixed IOPS (20%) | p99 Lat (10%) | Composite |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | raid1-ftt1-thick | vSAN RAID-1 | 100.0 | 59.6 | 100.0 | 100.0 | **87.9** |
| 2 | raid5-ftt1-alt | vSAN RAID-5 | 33.1 | 83.9 | 46.8 | 8.3 | **48.6** |
| 3 | raid5-ftt1 | vSAN RAID-5 | 31.7 | 100.0 | 19.7 | 8.1 | **47.4** |
| 4 | workload-share-j7hfh | NFS Endurance | 29.9 | 62.1 | 32.4 | 15.9 | **38.7** |
| 5 | raid1-ftt1 | vSAN RAID-1 | 13.6 | 58.2 | 9.5 | 3.7 | **25.2** |
| 6 | workload-share-3hq5c | NFS Endurance | 13.6 | 21.3 | 15.7 | 5.6 | **15.6** |
| 7 | workload-share-x1ydq | NFS Endurance | 9.0 | 7.9 | 8.8 | 2.3 | **7.9** |

### Per-Workload Breakdown

#### Random 4K IOPS

| Rank | Target | Type | Total IOPS | Score |
| --- | --- | --- | --- | --- |
| 1 | raid1-ftt1-thick | vSAN RAID-1 | 46164 | 100.0 |
| 2 | raid5-ftt1-alt | vSAN RAID-5 | 15276 | 33.1 |
| 3 | raid5-ftt1 | vSAN RAID-5 | 14623 | 31.7 |
| 4 | workload-share-j7hfh | NFS Endurance | 13812 | 29.9 |
| 5 | workload-share-3hq5c | NFS Endurance | 6300 | 13.6 |
| 6 | raid1-ftt1 | vSAN RAID-1 | 6298 | 13.6 |
| 7 | workload-share-x1ydq | NFS Endurance | 4132 | 9.0 |

#### Sequential 1M Throughput

| Rank | Target | Type | Total MiB/s | Score |
| --- | --- | --- | --- | --- |
| 1 | raid5-ftt1 | vSAN RAID-5 | 2018.4 | 100.0 |
| 2 | raid5-ftt1-alt | vSAN RAID-5 | 1692.9 | 83.9 |
| 3 | workload-share-j7hfh | NFS Endurance | 1253.2 | 62.1 |
| 4 | raid1-ftt1-thick | vSAN RAID-1 | 1202.5 | 59.6 |
| 5 | raid1-ftt1 | vSAN RAID-1 | 1173.7 | 58.2 |
| 6 | workload-share-3hq5c | NFS Endurance | 429.5 | 21.3 |
| 7 | workload-share-x1ydq | NFS Endurance | 159.1 | 7.9 |

#### Mixed 70/30 4K IOPS

| Rank | Target | Type | Total IOPS | Score |
| --- | --- | --- | --- | --- |
| 1 | raid1-ftt1-thick | vSAN RAID-1 | 17942 | 100.0 |
| 2 | raid5-ftt1-alt | vSAN RAID-5 | 8389 | 46.8 |
| 3 | workload-share-j7hfh | NFS Endurance | 5820 | 32.4 |
| 4 | raid5-ftt1 | vSAN RAID-5 | 3526 | 19.7 |
| 5 | workload-share-3hq5c | NFS Endurance | 2824 | 15.7 |
| 6 | raid1-ftt1 | vSAN RAID-1 | 1702 | 9.5 |
| 7 | workload-share-x1ydq | NFS Endurance | 1584 | 8.8 |

#### p99 Latency — Random 4K (lower is better)

| Rank | Target | Type | Avg p99 (ns) | Score |
| --- | --- | --- | --- | --- |
| 1 | raid1-ftt1-thick | vSAN RAID-1 | 12890112 | 100.0 |
| 2 | workload-share-j7hfh | NFS Endurance | 24248320 | 15.9 |
| 3 | workload-share-3hq5c | NFS Endurance | 31260672 | 5.6 |
| 4 | raid1-ftt1 | vSAN RAID-1 | 47775744 | 3.7 |
| 5 | workload-share-x1ydq | NFS Endurance | 50135040 | 2.3 |
| 6 | raid5-ftt1 | vSAN RAID-5 | 50593792 | 8.1 |
| 7 | raid5-ftt1-alt | vSAN RAID-5 | 51314688 | 8.3 |

