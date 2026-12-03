ANSIBLE := ansible-playbook -i ansible/inventory/hosts.ini
export KUBECONFIG := $(CURDIR)/kubeconfig
export ANSIBLE_CONFIG := $(CURDIR)/ansible/ansible.cfg

.PHONY: cluster kubeconfig stack vault-secret bench profile drill-oom upgrade alerts isolate-control-plane experiments drill-node-down drill-node-up decommission gpu-node gpu-smoke gpu-serve drill-gpu-pending

cluster:
	$(ANSIBLE) ansible/playbooks/site.yml

kubeconfig:
	$(ANSIBLE) ansible/playbooks/fetch-kubeconfig.yml

stack:
	$(ANSIBLE) ansible/playbooks/deploy-stack.yml

vault-secret:
	$(ANSIBLE) ansible/playbooks/vault-secret.yml

bench:
	python3 bench/loadtest.py --concurrency 1,2,4,8 --requests 40 --out bench/results/baseline.csv

profile:
	$(ANSIBLE) ansible/playbooks/profile.yml

drill-oom:
	kubectl apply -f chaos/oom-demo.yaml
	@echo "Now follow chaos/runbooks/RUNBOOK-OOM.md"

# ---------- SRE layer: alerts, isolation, drills, tuning ----------
alerts:
	kubectl apply -f k8s/observability/alerts.yaml
	kubectl -n monitoring get prometheusrule lab-alerts

isolate-control-plane:
	kubectl taint nodes -l node-role.kubernetes.io/control-plane=true node-role.kubernetes.io/control-plane=:NoSchedule --overwrite
	kubectl -n llm rollout restart deploy/vllm-cpu-predictor
	kubectl -n llm rollout status deploy/vllm-cpu-predictor --timeout=900s
	kubectl -n llm get pods -o wide

experiments:
	./bench/experiments.sh

drill-node-down:
	./chaos/node-down.sh stop

drill-node-up:
	./chaos/node-down.sh start

upgrade:
	$(ANSIBLE) ansible/playbooks/upgrade.yml

# ---------- Phase 2: GPU ----------
gpu-node:
	$(ANSIBLE) ansible/playbooks/gpu-node.yml

gpu-smoke:
	kubectl -n gpu-operator delete pod gpu-smoke-test --ignore-not-found
	kubectl apply -f k8s/gpu/smoke-test.yaml
	kubectl -n gpu-operator wait pod/gpu-smoke-test --for=jsonpath='{.status.phase}'=Succeeded --timeout=300s
	kubectl -n gpu-operator logs gpu-smoke-test

gpu-serve:
	kubectl apply -f k8s/kserve/vllm-gpu-isvc.yaml
	kubectl -n llm wait isvc/vllm-gpu --for=condition=Ready --timeout=1200s

drill-gpu-pending:
	kubectl apply -f chaos/gpu-pending.yaml
	@echo "Now follow chaos/runbooks/RUNBOOK-GPU-PENDING.md"

decommission:
	@test -n "$(NODE)" || (echo "usage: make decommission NODE=<inventory_hostname>"; exit 1)
	$(ANSIBLE) ansible/playbooks/decommission.yml -e target_node=$(NODE)

# ---------- Infrastructure fault drills (TLS / DNS / clock skew) ----------
.PHONY: drill-tls-setup drill-dns-debug drill-clock-status
drill-tls-setup:
	./chaos/infra/tls-drill.sh setup

drill-dns-debug:
	./chaos/infra/dns-drill.sh debug-pod
	./chaos/infra/dns-drill.sh check

drill-clock-status:
	./chaos/infra/clock-drill.sh status

# ---------- AWS (Terraform) ----------
.PHONY: aws-plan aws-apply aws-destroy inventory-aws nginx vllm-nodeport drill-nginx-probe
TF_ENV ?= dev
TF := terraform -chdir=infra/aws/envs/$(TF_ENV)

aws-plan:
	$(TF) init -backend-config=backend.hcl -input=false
	$(TF) plan -out=tfplan

aws-apply:
	$(TF) apply tfplan

aws-destroy:
	$(TF) destroy

inventory-aws:
	./infra/aws/render-inventory.sh $(TF_ENV)

nginx:
	$(ANSIBLE) ansible/playbooks/nginx.yml

vllm-nodeport:
	kubectl apply -f k8s/kserve/vllm-nodeport.yaml

drill-nginx-probe:
	./chaos/infra/nginx-failover.sh probe

# ---------- CPU Manager (exclusive cores) ----------
.PHONY: cpu-manager experiments-cpumanager
POLICY ?= static
cpu-manager:
	$(ANSIBLE) ansible/playbooks/cpu-manager.yml -e cpu_manager_policy=$(POLICY)

experiments-cpumanager:
	./bench/experiments-cpumanager.sh

.PHONY: cpu-topology experiments-ccx grafana-sustained profile-load experiments-blocktime pgbench
cpu-topology:
	./bench/cpu-topology.sh

experiments-ccx:
	./bench/experiments-ccx.sh

grafana-sustained:
	./bench/grafana-sustained.sh

profile-load:
	./bench/profile-under-load.sh

experiments-blocktime:
	./bench/experiments-blocktime.sh

pgbench:
	./bench/pgbench-experiments.sh

# ---------- platform standards as Kyverno policies (docs/labs/KYVERNO-POLICY.zh-TW.md) ----------
# policy-test needs only the kyverno CLI (brew install kyverno); policy-kind needs kind + helm + Docker.
POLICY_KUBECONFIG := $(HOME)/.kube/kind-policy-lab
.PHONY: policy-test policy-kind policy-kind-down policy-e2e
policy-test:
	kyverno test policy/kyverno/tests

policy-kind:
	KUBECONFIG=$(POLICY_KUBECONFIG) kind create cluster --name policy-lab 2>/dev/null || true
	KUBECONFIG=$(POLICY_KUBECONFIG) policy/kyverno/e2e.sh

policy-kind-down:
	KUBECONFIG=$(POLICY_KUBECONFIG) kind delete cluster --name policy-lab

policy-e2e:   # against the lab cluster in ./kubeconfig
	policy/kyverno/e2e.sh
