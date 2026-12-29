package verification

import (
	"bufio"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// The shell proof reads the decision records with awk
// (scripts/decision-records.awk), this package with readRecords. The two have
// to agree, so both are held to one set of crafted answers:
// .github/scripts/proof-records.tsv names each answer, the state the shell
// reader must give it and the state this one must. proof-controls.sh checks
// the other column.
func TestReadersAgreeOnCraftedAnswers(t *testing.T) {
	dir := filepath.Join("..", "..", ".github", "scripts")
	table, err := os.Open(filepath.Join(dir, "proof-records.tsv"))
	if err != nil {
		t.Fatal(err)
	}
	defer table.Close()

	attempt := Attempt{
		Spec: DenialSpec{
			Publisher: Identity{Username: "testuser", ClientID: "trailmq-verify-restricted-aaaaaaaaaaaa"},
			Topic:     "restricted/ops/config",
		},
		NotBefore: time.Date(2026, 12, 28, 9, 0, 0, 0, time.UTC),
		Client:    ClientUnacknowledged,
	}

	answers := 0
	scanner := bufio.NewScanner(table)
	for scanner.Scan() {
		line := strings.TrimRight(scanner.Text(), "\r")
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Split(line, "\t")
		if len(fields) < 3 {
			t.Fatalf("the table has a row with %d columns, want at least 3: %q", len(fields), line)
		}
		name, shell, launcher := fields[0], fields[1], fields[2]
		answers++

		// The only difference the table may hold: a shell reader that says
		// "unreadable" for something it does not decode.
		if shell != launcher && shell != BrokerUnreadable {
			t.Errorf("%s: the table lets the shell reader say %q where this one says %q", name, shell, launcher)
		}

		body, err := os.ReadFile(filepath.Join(dir, "proof-records", name+".json"))
		if err != nil {
			t.Errorf("%s: %v", name, err)
			continue
		}
		got := judgeRecords(body, attempt)
		if got.State != launcher {
			t.Errorf("%s: read as %q (%s), want %q", name, got.State, got.Why, launcher)
		}
		if (got.State == BrokerDenied) != (got.Record != "" && got.Reason != "") {
			t.Errorf("%s: state %q with record %q and reason %q", name, got.State, got.Record, got.Reason)
		}
	}
	if answers == 0 {
		t.Fatal("the table is empty — no answer was read")
	}
}

// A key counts only where it stands in a record itself.
func TestReadRecordsKeepsOnlyARecordsOwnFields(t *testing.T) {
	records, err := readRecords([]byte(`{"clientId":"outside","items":[` +
		`{"meta":{"clientId":"nested","user":"nested"},"clientId":"own","tags":[{"user":"nested"}],"user":"u","reason":null}` +
		`],"total":1}`))
	if err != nil {
		t.Fatal(err)
	}
	if len(records) != 1 || records[0].ClientID != "own" || records[0].User != "u" || records[0].Reason != "" {
		t.Errorf("read %+v", records)
	}
}

func TestReadRecordsTellsNoListFromNoForm(t *testing.T) {
	for body, want := range map[string]error{
		``:                                    errNoList,
		`<html>`:                              errNoList,
		`[]`:                                  errNoList,
		`{}`:                                  errNoList,
		`{"items":null}`:                      errNoList,
		`{"items":{}}`:                        errNoList,
		`{"items":[]} x`:                      errNoForm,
		`{"items":[],"items":[]}`:             errNoForm,
		`{"items":[{"a":1,"a":2}]}`:           errNoForm,
		`{"items":[{"clientId":7}]}`:          errNoForm,
		`{"items":[{"reason":"a\tb"}]}`:       errNoForm,
		`{"items":[{"clientId":"x"}`:          errNoForm,
		`{"items":[{"clientId":"x"},]}`:       errNoForm,
		`{"items":["x"]}`:                     errNoForm,
		`{"items":[{"other":"a\tb","n":01}]}`: errNoForm,
	} {
		if _, err := readRecords([]byte(body)); err != want {
			t.Errorf("%s: %v, want %v", body, err, want)
		}
	}
	if _, err := readRecords([]byte(`{"items":[{"other":"a\tb","n":1}]}`)); err != nil {
		t.Errorf("a control character in a field this check does not compare: %v", err)
	}
}
