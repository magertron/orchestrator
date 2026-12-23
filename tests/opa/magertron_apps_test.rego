# Two apps holding the same call (2026-12-15): Magertron combines them, never picks one.
# Run: tests/opa/run.sh  (renders the chart's magertron.rego + magertron-apps.rego, then opa test)
package magertron_test

import data.magertron

call := {"namespace": "crm", "server": "magertron-crm-core", "tool": "mark_opportunity_won",
	"subject": "crm-agent", "on_behalf_of": "sam", "arguments": {"id": "opp-1"}}

# An app's module as kube-mgmt loads it: package magertron.apps.<app>.
app(reason, approvers, ttl) := {"namespaces": ["crm"], "deny": {reason}, "hold_deny": {reason},
	"hold_request": {"reason": reason, "approvers": approvers, "ttl_seconds": ttl}}

crm := app("Winning a deal needs a sales manager", ["ann"], 900)

test_one_app if {
	d := magertron.decision with input as call with data.magertron.apps as {"magertron-crm": crm}
	d.allow == false
	d.hold == {"reason": "Winning a deal needs a sales manager", "approvers": ["ann"],
		"ttl_seconds": 900, "apps": ["magertron-crm"]}
}

test_two_apps_same_approvers if {
	cockpit := app("Cockpit: a won deal is checked first", ["ann"], 900)
	d := magertron.decision with input as call
		with data.magertron.apps as {"magertron-crm": crm, "magertron-cockpit": cockpit}
	d.hold.approvers == ["ann"]
	d.hold.apps == ["magertron-cockpit", "magertron-crm"]
	d.hold.reason == "Cockpit: a won deal is checked first; Winning a deal needs a sales manager"
	d.reasons == ["Cockpit: a won deal is checked first", "Winning a deal needs a sales manager"]
}

test_two_apps_different_approvers_union if {
	cockpit := app("Cockpit: a won deal is checked first", ["bob", "ann"], 900)
	d := magertron.decision with input as call
		with data.magertron.apps as {"magertron-crm": crm, "magertron-cockpit": cockpit}
	d.hold.approvers == ["ann", "bob"]
}

test_same_reason_once if {
	d := magertron.decision with input as call
		with data.magertron.apps as {"magertron-crm": crm, "magertron-cockpit": crm}
	d.hold.reason == "Winning a deal needs a sales manager"
}

test_different_ttls_shortest if {
	# The shorter one is on the app that is SECOND by name: picking the first would give 3600.
	cockpit := app("Cockpit: a won deal is checked first", ["ann"], 3600)
	d := magertron.decision with input as call
		with data.magertron.apps as {"magertron-crm": object.union(crm, {"hold_request": {"ttl_seconds": 300}}),
			"magertron-cockpit": cockpit}
	d.hold.ttl_seconds == 300
}

test_missing_ttl_counts_as_default if {
	long := app("Cockpit: a won deal is checked first", ["ann"], 3600)
	d := magertron.decision with input as call
		with data.magertron.apps as {"magertron-crm": object.remove(crm, ["hold_request"]),
			"magertron-cockpit": long, "magertron-x": {"namespaces": ["crm"], "deny": {"x"}, "hold_deny": {"x"},
				"hold_request": {"reason": "x", "approvers": ["ann"]}}}
	d.hold.ttl_seconds == 900
}

# Stricter union: an app that names nobody does not widen the list.
test_one_names_people_one_names_nobody_only_the_named if {
	open := app("Cockpit: a won deal is checked first", [], 900)
	d := magertron.decision with input as call
		with data.magertron.apps as {"magertron-crm": crm, "magertron-cockpit": open}
	d.hold.approvers == ["ann"]
	d.hold.apps == ["magertron-cockpit", "magertron-crm"]
}

test_one_names_people_one_gives_no_list_only_the_named if {
	open := {"namespaces": ["crm"], "deny": {"c"}, "hold_deny": {"c"},
		"hold_request": {"reason": "c", "ttl_seconds": 900}}
	not "approvers" in object.keys(open.hold_request)
	d := magertron.decision with input as call
		with data.magertron.apps as {"magertron-crm": crm, "magertron-cockpit": open}
	d.hold.approvers == ["ann"]
}

# Only when EVERY holding app names nobody: empty - anyone allowed to decide holds in the namespace.
test_all_name_nobody_anyone_allowed if {
	open := app("Cockpit: a won deal is checked first", [], 900)
	d := magertron.decision with input as call
		with data.magertron.apps as {"magertron-crm": object.union(crm, {"hold_request": {"approvers": []}}),
			"magertron-cockpit": open}
	d.hold.approvers == []
}

test_one_denies_one_holds_is_a_deny if {
	limit := {"namespaces": ["crm"], "deny": {"Cockpit: deals over $1M are refused"}}
	d := magertron.decision with input as call
		with data.magertron.apps as {"magertron-crm": crm, "magertron-cockpit": limit}
	d.allow == false
	not d.hold
	d.reasons == ["Cockpit: deals over $1M are refused", "Winning a deal needs a sales manager"]
}

test_one_app_denies_and_holds_is_a_deny if {
	both := object.union(crm, {"deny": {"Winning a deal needs a sales manager", "over the limit"}})
	d := magertron.decision with input as call with data.magertron.apps as {"magertron-crm": both}
	not d.hold
}

test_other_namespace_not_combined if {
	other := object.union(app("Cockpit: a won deal is checked first", ["bob"], 60), {"namespaces": ["cockpit"]})
	d := magertron.decision with input as call
		with data.magertron.apps as {"magertron-crm": crm, "magertron-cockpit": other}
	d.hold == {"reason": "Winning a deal needs a sales manager", "approvers": ["ann"],
		"ttl_seconds": 900, "apps": ["magertron-crm"]}
}

test_no_app_holds if {
	d := magertron.decision with input as call with data.magertron.apps as {}
	d == {"allow": true}
}

# Czartup reads this to know two apps' holds are combined here (2 = combined; 1 = first by name).
test_collector_says_it_combines if {
	magertron.apps_collector == 2
}
