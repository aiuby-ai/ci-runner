# AIUBY self-hosted runner

Run your [AIUBY](https://aiuby.com) CI/CD jobs on your own VM or Kubernetes cluster. The runner only opens outbound HTTPS connections: no inbound port is needed.

Runner `0.6.4`, job images `0.24.0`, `linux/amd64`.

## VM with Docker

1. Register the runner in AIUBY (Software Delivery › Operação). The key is shown once.
2. Install, naming the languages your jobs use (`node`, `python`, `go`, `php`, `java`, `dotnet`, `ruby`):

```bash
curl -fsSLo aiuby-runner.sh https://raw.githubusercontent.com/aiuby-ai/ci-runner/main/install.sh
less aiuby-runner.sh
sudo bash aiuby-runner.sh node python
```

The installer asks for the key, pulls each image or builds it from this repository, and starts the runner. Run it again to update or to add a language.

**Access to the Docker socket is equivalent to root on the machine. Use a VM dedicated to the runner.**

Pipelines whose repository is hosted in AIUBY Code Repository need runner `0.6.4` or newer and outbound access to `https://git.aiuby.com`.

## Kubernetes

Build the images and push them to a registry your cluster can read:

```bash
git clone --depth 1 -b v0.6.4 https://github.com/aiuby-ai/ci-runner && cd ci-runner
docker build -t REGISTRY/aiuby-ci-runner:0.6.4 runner
docker push REGISTRY/aiuby-ci-runner:0.6.4
bash executor/build.sh 0.24.0 node
docker tag aiuby-executor-ci-node:0.24.0 REGISTRY/aiuby-executor-ci-node:0.24.0
docker push REGISTRY/aiuby-executor-ci-node:0.24.0
```

In `install.yaml`, replace both `image: ghcr.io/aiuby-ai/ci-runner:0.6.4` lines with your runner image and add `{ name: AIUBY_RUNNER_IMAGE_NODE22, value: REGISTRY/aiuby-executor-ci-node:0.24.0 }` to the first Deployment. The Docker sidecar pulls the job image without registry credentials, so that repository must allow anonymous reads from the cluster network. Then:

```bash
kubectl create namespace aiuby-runner
kubectl -n aiuby-runner create secret generic aiuby-ci-runner --from-file=key=./runner-key.txt
kubectl apply -f install.yaml
```

Jobs run in a privileged Docker-in-Docker sidecar, in a dedicated namespace. The manifest also has an optional Ansible-only runner, which needs its own key; remove that Deployment if you do not use it.

## Settings

On a VM, put these in `/etc/aiuby-runner/runner.env` (`NAME=value`, one per line) and run the installer again.

| Variable | Default |
|---|---|
| `AIUBY_RUNNER_KINDS` | all of `pipeline,code,ansible,db_apply,db_plan,db_changeset` |
| `AIUBY_RUNNER_MEMORY`, `AIUBY_RUNNER_CPUS`, `AIUBY_RUNNER_PIDS` | `4g`, `2`, `1024` per container |
| `AIUBY_RUNNER_IMAGE_NODE22`, `_PYTHON312`, `_GO126`, `_PHP83`, `_JAVA21`, `_DOTNET8`, `_RUBY33` | the image prepared by the installer; set to use a mirror |
| `AIUBY_DB_<DATABASE>` | database connection for approved migrations; it stays on the runner |

Documentation: [Portuguese](https://aiuby.com/pt-br/docs/engenharia/runner) · [English](https://aiuby.com/docs/engenharia/runner)

## Source

This repository is generated from AIUBY's main codebase, so pull requests are not merged here. The source is published so you can inspect what runs on your machines and use it with your AIUBY account; no open source license is granted for AIUBY's code. Third-party software in the images keeps its own license.
