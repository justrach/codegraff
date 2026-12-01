# Worker reuse grid

Run `graff learn roster-grid` in a terminal. Standard release builds include this command independently of the optional learning engine. The offline grid uses Python 3.9+ and the standard library: no model calls, login, project checkout or configuration file. Use `--format json` to process the result programmatically.

The grid distinguishes a lead answering alone, a fresh reader, and the same retained reader. Each can answer with or without rereading a previous input. Rows without enough evidence stay out of the cells. The default experiment mutates small scripted policies and runs them against generated inputs. Their work units are not measurements of model performance.

To inspect live evidence without spending more, run `graff learn roster-grid --replay attempts.jsonl --format table`. Only training examples compete in each cell. Shipping recommendations are separate and require matched controls on both training and held-out cases.

`graff learn roster-grid --live --help` describes the explicit live controls. Supply the lead and reader models and their signed-in route. Live trials check that the lead and reader answered correctly and used the requested route. Raw files stay in a new private directory. These trials require POSIX process-group supervision and use the selected subscription; they are never part of the default action. Requested speed is not proof of served speed. Different binary or route fingerprints do not compete in the same cell.

For an opt-in comparison in ordinary sessions, `GRAFF_WORKER_ROSTER=1 graff` reminds the lead about recently completed retained workers before a human follow-up. It does not start a worker, retain an ordinary worker, or force reuse. Without the switch, behavior is unchanged.
