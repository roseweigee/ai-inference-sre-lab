ANSIBLE := ansible-playbook -i ansible/inventory/hosts.ini
export KUBECONFIG := $(CURDIR)/kubeconfig
export ANSIBLE_CONFIG := $(CURDIR)/ansible/ansible.cfg

.PHONY: cluster kubeconfig stack vault-secret bench profile drill-oom upgrade decommission gpu-node gpu-smoke gpu-serve drill-gpu-pending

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
