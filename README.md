# AIUBY self-hosted runner

Run your [AIUBY](https://aiuby.com) CI/CD jobs on your own VM or Kubernetes cluster. The runner only opens outbound HTTPS connections: no inbound port is needed.

| Image | Use |
|---|---|
| `ghcr.io/aiuby-ai/ci-runner:0.6.0` | the runner |
| `ghcr.io/aiuby-ai/executor-ci-<language>:0.22.1` | job image, downloaded by the runner on first use (`node`, `python`, `go`, `php`, `java`, `dotnet`, `ruby`) |

Images are `linux/amd64`. Published version tags are not overwritten.

## VM with Docker

1. Register the runner in AIUBY (Software Delivery › Operação). The key is shown once.
2. Create the folders and save the key. The command waits for you to paste the key, so it stays out of your shell history:

```bash
sudo install -d -m 700 -o 10001 -g 10001 /etc/aiuby-runner /var/lib/aiuby-runner
sudo bash -c 'umask 077; read -rsp "Runner key: " k; printf %s "$k" > /etc/aiuby-runner/key; chown 10001:10001 /etc/aiuby-runner/key'
```

3. Start the runner:

```bash
sudo docker run -d --name aiuby-ci-runner --restart unless-stopped \
  --group-add "$(stat -c %g /var/run/docker.sock)" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v /etc/aiuby-runner:/etc/aiuby-runner:ro \
  -v /var/lib/aiuby-runner:/var/lib/aiuby-runner \
  ghcr.io/aiuby-ai/ci-runner:0.6.0
```

Keep `/var/lib/aiuby-runner` mounted at the same path on both sides: job containers use it for the cache.

**Access to the Docker socket is equivalent to root on the machine. Use a VM dedicated to the runner.**

## Kubernetes

```bash
kubectl create namespace aiuby-runner
kubectl -n aiuby-runner create secret generic aiuby-ci-runner --from-file=key=./runner-key.txt
kubectl apply -f https://raw.githubusercontent.com/aiuby-ai/ci-runner/main/install.yaml
```

Jobs run in a privileged Docker-in-Docker sidecar, in a dedicated namespace. The manifest also has an optional Ansible-only runner, which needs its own key; remove that Deployment if you do not use it.

## Settings

| Variable | Default |
|---|---|
| `AIUBY_RUNNER_KINDS` | all of `pipeline,code,ansible,db_apply,db_plan,db_changeset` |
| `AIUBY_RUNNER_MEMORY`, `AIUBY_RUNNER_CPUS`, `AIUBY_RUNNER_PIDS` | `4g`, `2`, `1024` per container |
| `AIUBY_RUNNER_IMAGE_NODE22`, `_PYTHON312`, `_GO126`, `_PHP83`, `_JAVA21`, `_DOTNET8`, `_RUBY33` | the public images above; set to use a mirror |
| `AIUBY_DB_<DATABASE>` | database connection for approved migrations; it stays on the runner |

Documentation: [Portuguese](https://aiuby.com/pt-br/docs/engenharia/runner) · [English](https://aiuby.com/docs/engenharia/runner)

## Source

This repository is generated from AIUBY's main codebase, so pull requests are not merged here. The source is published so you can inspect what runs on your machines and use it with your AIUBY account; no open source license is granted for AIUBY's code. Third-party software in the images keeps its own license.
