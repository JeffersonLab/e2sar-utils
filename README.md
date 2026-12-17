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
  E2SAR data directly; no ET system is started. `RECV_IP` is exported so
  `services.yaml` can reference `${RECV_IP}`.
- `et_entrypoint.sh`: ET pipeline. Starts `et_start` and the `ersap-et-receiver`
  bridge, then ERSAP. Select it with `--entrypoint /usr/local/bin/et_entrypoint.sh`.

Both require `EJFAT_URI`. Set `RECV_IP` explicitly to the node's data-plane address;
otherwise the third address from `hostname -I` is used.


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

#### Building Docker image

```
docker build --target deploy -t haidis-dp:latest -f Dockerfile.cli .
```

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
```
docker login
docker tag haidis-dp:latest gurjyan/haidis-dp:latest
docker push gurjyan/haidis-dp:latest
```
#### Pulling and running docker image on Perlmutter

```
podman-hpc pull docker.io/gurjyan/haidis-dp:latest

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

