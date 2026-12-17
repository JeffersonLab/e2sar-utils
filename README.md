# ERSAP Data Processing Pipeline README

Welcome! This project provides a streaming data processing pipeline built on **ERSAP**, integrating **EJFAT reassembly**, **shared memory transport**, and a **reactive actor-based processing model**. 
It is designed for high-throughput environments such as HPC systems, with deployment handled through a containerized workflow.

This README will guide you through:
- How the pipeline is structured  
- How to configure key actors  
- How to run the system using the `haidis-dp` container  
- Useful HPC commands for working in this environment  

---

## Overview
# ERSAP Data Processing Pipeline

Welcome! This project provides a streaming data processing pipeline built on **ERSAP**, integrating **EJFAT reassembly**, **shared memory transport**, and a **reactive actor-based processing model**.

It is designed for high-throughput environments such as HPC systems, with deployment handled through a containerized workflow.

---

## Overview

The pipeline consists of several coordinated components:

- **EJFAT Reassembly**  
  Reconstructs incoming data streams into complete events.

- **ERSAP Shared Memory Handling**  
  Enables efficient inter-process communication using shared memory buffers.

- **Reactive Actor-Based Processing Pipeline**  
  Data flows through modular actors that process, transform, and forward events.

All components are orchestrated inside the **`haidis-dp` container**, ensuring consistent deployment across systems.

---

## Configuration

ERSAP actors are configured via a YAML file:


$ERSAP_USER_DATA/config/services.yaml

On Perlmutter the host directory is `/global/cfs/cdirs/amsc016/haidis/ersap-data`,
so the file is `/global/cfs/cdirs/amsc016/haidis/ersap-data/config/services.yaml`.

### Environment inside the container

`ERSAP_HOME` and `ERSAP_USER_DATA` are set by `ENV` lines in `Dockerfile.cli`
(the entrypoint scripts do **not** source `env.sh`):

| Variable | Default in image | How to change |
|---|---|---|
| `ERSAP_HOME` | `/work/ersap` | `-e ERSAP_HOME=...` (rarely needed) |
| `ERSAP_USER_DATA` | `/user_data` | bind-mount a host directory there with `-v <host-dir>:/user_data`, or mount elsewhere and pass `-e ERSAP_USER_DATA=<mount-point>` |

The user-data directory must contain `haidis.ersap` and `config/services.yaml`;
the entrypoint runs `ersap-shell $ERSAP_USER_DATA/haidis.ersap`.

`env.sh` is only for running on the host, outside the container: it sets
`ERSAP_HOME=$(pwd)/ersap` and `ERSAP_USER_DATA=/global/cfs/cdirs/amsc016/haidis/ersap-data`.

### Entrypoints

The image has two startup scripts in `/usr/local/bin/`:

- `noet_entrypoint.sh` (**default**): AFECS pipeline. `EjfatReceiverActor` receives
  E2SAR data directly; no ET system is started. `RECV_IP` is exported for
  `EjfatReceiverActor` (see below).
- `et_entrypoint.sh`: ET pipeline. Starts `et_start` and the `ersap-et-receiver`
  bridge, then ERSAP. Select it with `--entrypoint /usr/local/bin/et_entrypoint.sh`.

Both require `EJFAT_URI`. Set `RECV_IP` explicitly to the node's data-plane address;
otherwise the third address from `hostname -I` is used.

### EjfatReceiverActor: `ejfat_uri` and `recv_ip`

`EjfatReceiverActor` takes each of these values from the first source that has it:

| Value | 1. `services.yaml` key | 2. Environment variable | 3. Default |
|---|---|---|---|
| EJFAT URI | `ejfat_uri` | `EJFAT_URI` | none (configure fails) |
| Receive IP | `recv_ip` | `RECV_IP` | `0.0.0.0` |

To keep `services.yaml` node-independent, **leave both keys out** of the `EjfatRecv`
section and pass the values to the container with `-e EJFAT_URI=... -e RECV_IP=...`.
A key present in `services.yaml` overrides the environment. With `verbose: true` the
C++ DPE log shows where each value came from, e.g. `recv_ip = 128.55.83.181  (env RECV_IP)`.

Do **not** write `recv_ip: ${RECV_IP}` (or any `${VAR}`) in `services.yaml`. The ERSAP
orchestrator evaluates values as FreeMarker templates whose only variables are
`input_file` and `output_file`; an undefined variable makes it exit silently right
after `Configuring services on ...`.

Other `EjfatRecv` keys: `recv_port`, `recv_threads`, `event_timeout_ms`, `max_wait_ms`,
`with_cp`, `validate_cert`, `rcv_socket_buf_size`, `verbose`. Unknown keys are ignored.


Below are examples of how to configure the two main actors used in this pipeline.

---

## HaidisGluexActor

This actor connects to an ET system and consumes events.

### Example

```yaml
- name: HaidisGluexActor
  class: org.jlab.ersap.actor.HaidisGluexActor
  properties:
    et_filename: "/tmp/et_sys"
    et_host: "localhost"
    et_port: 11111
    station_name: "ERSAP_STATION"
    verbose: true
**Parameters**
	et_filename — Path to the ET system file
	et_host — Host where the ET system is running
	et_port — Port number for ET connection
	station_name — Name of the ET station
	verbose — Enable detailed logging

#### HaidisGluexLinkActor

This actor writes processed data into shared memory.

Example
- name: HaidisGluexLinkActor
  class: org.jlab.ersap.actor.HaidisGluexLinkActor
  properties:
    verbose: true
    shm_write: true
    data_id: 1
    shm_name: "ersap_shm"
    sem_name: "ersap_sem"
    ack_sem_name: "ersap_ack_sem"
    shm_size: 1048576
**Parameters**
	verbose — Enable detailed logging
	shm_write — Enable shared memory writing
	data_id — Data stream identifier
	shm_name — Shared memory name
	sem_name — Synchronization semaphore
	ack_sem_name — Acknowledgment semaphore
	shm_size — Shared memory size (bytes)

#### Running with haidis-dp Container

The pipeline is deployed using the haidis-dp container via podman-hpc.

### Docker image

#### Building the e2sar-utils package natively (e.g. on tania)

Prerequisites, found by meson through `pkg-config` or environment variables:

| Dependency | How it is found |
|---|---|
| C++17 compiler, `meson`, `ninja`, `pkg-config` | `PATH` |
| E2SAR >= 0.3.0 (brings gRPC >= 1.74.1, protobuf, Boost >= 1.83) | `pkg-config e2sar` via `PKG_CONFIG_PATH` (linked statically) |
| ROOT (Core, RIO, Tree) | `root-config` on `PATH`, after `source <root>/bin/thisroot.sh` |
| CODA ET (`enable_et`, default on) | `$CODA` (repo `coda/`) |
| ERSAP C++ + xMsg (`enable_ersap`, default on) | `libersap.so` and `libxmsg.so` in `$ERSAP_HOME/lib` (checked first) or `$ERSAP_HOME/lib64`; tracked in git under `ersap/lib` |
| JDK (`enable_jni`, default off) | `$JAVA_HOME` |

Build and install the EJFAT actors into `$ERSAP_HOME/lib`, where `c_dpe` finds them:

```
cd e2sar-utils
source ../root/bin/thisroot.sh            # ROOT installed one directory above e2sar-utils
export PKG_CONFIG_PATH=<e2sar-install>/lib64/pkgconfig:$PKG_CONFIG_PATH   # or lib/pkgconfig
export CODA=$PWD/coda
source env.sh                             # sets ERSAP_HOME=$PWD/ersap and adds its lib dirs to LD_LIBRARY_PATH

meson setup build --prefix $ERSAP_HOME --libdir lib    # shows "Message: ERSAP libraries: .../ersap/lib"
#   options: -Denable_jni=true  -Denable_et=false  -Denable_ersap=false  -Denable_tests=false
sed -i 's/-std=c++11//g' build/build.ninja             # remove a flag conflicting with ROOT's C++ standard
meson compile -C build
meson install -C build

ldd $ERSAP_HOME/lib/libEjfatReceiverActor.so | grep -E 'ersap|not found'   # no "not found"
```

This installs `libEjfatReceiverActor.so` and `libEjfatProcessorActor.so` in `$ERSAP_HOME/lib`
and the executables (`ersap-et-receiver`, `ersap-processor-actor`, root reader) in `$ERSAP_HOME/bin`.
`env.sh` must be sourced from inside `e2sar-utils`. To reconfigure an existing build directory use
`meson setup --reconfigure build` (or `rm -rf build`).

Host-built `libEjfat*` libraries are excluded from the Docker build context (`.dockerignore`);
the image compiles its own.

#### Building Docker image

A fresh clone of the `ersap-et-support` branch is a complete build context
(`coda/`, `ersap/` including `libersap.so`/`libxmsg.so`, sources, entrypoint scripts).
Build on an x86_64 Linux host with Docker or Podman and internet access:

```
git clone -b ersap-et-support https://github.com/JeffersonLab/e2sar-utils.git
cd e2sar-utils
docker build --no-cache --target deploy -t haidis-dp:<tag> -f Dockerfile.cli .
```

Verify the image:

```
docker inspect -f '{{.Config.Entrypoint}} {{.Created}}' haidis-dp:<tag>
# [/usr/local/bin/noet_entrypoint.sh] <build time>

docker run --rm --entrypoint bash haidis-dp:<tag> -c \
  'ls -l $ERSAP_HOME/lib/libEjfat* && LD_LIBRARY_PATH=$ERSAP_HOME/lib:$LD_LIBRARY_PATH ldd $ERSAP_HOME/lib/libEjfatReceiverActor.so | grep -E "ersap|not found"'
```

Podman on tania: storage is configured in `~/.config/containers/storage.conf` to live in
`/var/tmp/podman-$USER` (home is NFS). `/var/tmp` is cleaned of files unused for 30 days, which
corrupts old images (`locating item named "manifest" ... file does not exist`). If that happens,
stop any running `podman` processes and run `podman system reset -f`, then rebuild.

#### Running Docker image locally at JLAB
Note: The environment variables EJFAT_URI (the reserved load balancer instance)
and RECV_IP must be properly set before running the application.

```
# Default (no-ET / AFECS) pipeline
docker run --network=host --ulimit nofile=65536:65536 -v $ERSAP_USER_DATA:/user_data -e EJFAT_URI=$EJFAT_URI -e RECV_IP=$RECV_IP haidis-dp:latest

# ET pipeline
docker run --network=host --ulimit nofile=65536:65536 --entrypoint /usr/local/bin/et_entrypoint.sh -v $ERSAP_USER_DATA:/user_data -e EJFAT_URI=$EJFAT_URI -e RECV_IP=$RECV_IP haidis-dp:latest

# Interactive shell
docker run -it --network=host --entrypoint /bin/bash -v $ERSAP_USER_DATA:/user_data -e EJFAT_URI=$EJFAT_URI -e RECV_IP=$RECV_IP haidis-dp:latest
```

#### Pushing the docker image to docker hub
Use fully qualified names (required when `docker` is Podman) and push a version tag as well as `latest`:
```
docker login docker.io
docker tag haidis-dp:<tag> docker.io/gurjyan/haidis-dp:<tag>
docker tag haidis-dp:<tag> docker.io/gurjyan/haidis-dp:latest
docker push docker.io/gurjyan/haidis-dp:<tag>
docker push docker.io/gurjyan/haidis-dp:latest
```
#### Pulling and running docker image on Perlmutter

```
podman-hpc pull docker.io/gurjyan/haidis-dp:latest     # or :<tag> to pin a specific build

# Default (no-ET / AFECS) pipeline
podman-hpc run --rm --network=host --group-add keep-groups --ulimit nofile=65536:65536 -v /global/cfs/cdirs/amsc016/haidis/ersap-data:/user_data -e EJFAT_URI=$EJFAT_URI -e RECV_IP=$RECV_IP docker.io/gurjyan/haidis-dp:latest

# ET pipeline
podman-hpc run --rm --network=host --group-add keep-groups --ulimit nofile=65536:65536 --entrypoint /usr/local/bin/et_entrypoint.sh -v /global/cfs/cdirs/amsc016/haidis/ersap-data:/user_data -e EJFAT_URI=$EJFAT_URI -e RECV_IP=$RECV_IP docker.io/gurjyan/haidis-dp:latest

# Interactive shell
podman-hpc run -it --network=host --group-add keep-groups --entrypoint /bin/bash -v /global/cfs/cdirs/amsc016/haidis/ersap-data:/user_data -e EJFAT_URI=$EJFAT_URI -e RECV_IP=$RECV_IP docker.io/gurjyan/haidis-dp:latest
```

`--network=host` is required (E2SAR receives UDP on the node's NIC) and
`--group-add keep-groups` keeps project group access to the CFS mount.
`net.core.rmem_max` on the host should be at least 64 MB; users cannot change it on
Perlmutter compute nodes.

#### Find the project numbers
sacctmgr -p show assoc where user=$USER format=Account,Cluster,QOS

#### Reserve a node
salloc -N 1 -C cpu -q interactive -t 01:00:00 -A m3792

#### common project specific scratch
/global/cfs/cdirs/m3792/haidis/sbatch
or
/global/cfs/cdirs/amsc016/haidis/sbatch


### HPC Environment Tips

**Check Project Allocations**
	sacctmgr show assoc user=$USER format=Account,User

**Allocate Compute Nodes**
	salloc -A <project> -N 1 -t 01:00:00

**Alternative (system dependent):**

	alloc -A <project> -N 1 -t 01:00:00

**Common Directory Paths**

Global storage

	/global/cfs/cdirs/amsc016/

Scratch space

	/pscratch/sd/<first_letter>/<username>/

#### Workflow Summary

	Configure actors in services.yaml
	Allocate HPC resources (if needed)
	Run the container using podman-hpc
	Monitor logs (enable verbose mode if needed)
	Tune parameters (threads, shared memory size, etc.)

#### Notes
	Start with verbose: true during testing
	Ensure shared memory size matches expected data rate
	Use interactive mode for debugging
	Keep configuration files under version control

This pipeline is designed to be flexible and modular, so feel free to extend it with additional actors or optimizations as needed.

