ANSIBLE := ansible-playbook -i ansible/inventory/hosts.ini
export KUBECONFIG := $(CURDIR)/kubeconfig
export ANSIBLE_CONFIG := $(CURDIR)/ansible/ansible.cfg

.PHONY: cluster kubeconfig stack vault-secret bench profile drill-oom upgrade decommission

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

decommission:
	@test -n "$(NODE)" || (echo "usage: make decommission NODE=<inventory_hostname>"; exit 1)
	$(ANSIBLE) ansible/playbooks/decommission.yml -e target_node=$(NODE)
