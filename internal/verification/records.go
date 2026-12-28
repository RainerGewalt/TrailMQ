package verification

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"regexp"
	"strings"
	"time"
)

// auditRecord is one entry of GET /api/v1/audit/messages, reduced to the
// fields a refusal is attributed by. The API carries no role and no record id.
type auditRecord struct {
	Timestamp    string
	ClientID     string
	Topic        string
	Action       string
	User         string
	Reason       string
	DeniedAction string
	DeniedTopic  string
}

// The two ways an answer can fail to be a list of records. Their texts are
// the shell reader's (scripts/decision-records.awk).
var (
	errNoList = errors.New("the answer carried no list of records")
	errNoForm = errors.New("the form of the answer was not understood")
)

// maxNesting bounds how deep a value inside the answer may be nested.
const maxNesting = 32

// readRecords reads the API's answer as a list of records.
//
// It is stricter than decoding into a struct, on purpose. The shell proof
// reads the same answers with awk, and the two readers have to agree: on what
// a record says, and on when an answer is not understood. So a key counts
// only where it stands in a record itself and only in its exact spelling, a
// key given twice has no value, and a field this check compares must be text
// without control characters — or null, which reads as not given. A nested
// value beside those fields is skipped.
//
// .github/scripts/proof-records.tsv lists crafted answers with what each
// reader must make of them.
func readRecords(body []byte) ([]auditRecord, error) {
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.UseNumber()

	if tok, err := dec.Token(); err != nil || tok != json.Delim('{') {
		return nil, errNoList
	}

	var records []auditRecord
	listed := false
	for dec.More() {
		key, err := readKey(dec)
		if err != nil {
			return nil, errNoForm
		}
		if key != "items" {
			if err := skipValue(dec); err != nil {
				return nil, errNoForm
			}
			continue
		}

		if listed {
			return nil, errNoForm
		}
		listed = true
		if tok, err := dec.Token(); err != nil || tok != json.Delim('[') {
			return nil, errNoList
		}
		for dec.More() {
			if tok, err := dec.Token(); err != nil || tok != json.Delim('{') {
				return nil, errNoForm
			}
			record, err := readRecord(dec)
			if err != nil {
				return nil, errNoForm
			}
			records = append(records, record)
		}
		if tok, err := dec.Token(); err != nil || tok != json.Delim(']') {
			return nil, errNoForm
		}
	}
	if tok, err := dec.Token(); err != nil || tok != json.Delim('}') {
		return nil, errNoForm
	}
	// Nothing may follow the answer.
	if _, err := dec.Token(); err != io.EOF {
		return nil, errNoForm
	}
	if !listed {
		return nil, errNoList
	}
	return records, nil
}

func readKey(dec *json.Decoder) (string, error) {
	tok, err := dec.Token()
	if err != nil {
		return "", err
	}
	key, ok := tok.(string)
	if !ok {
		return "", errNoForm
	}
	return key, nil
}

// readRecord reads one object of the list; its opening brace has been read.
func readRecord(dec *json.Decoder) (auditRecord, error) {
	var record auditRecord
	fields := map[string]*string{
		"timestamp":    &record.Timestamp,
		"clientId":     &record.ClientID,
		"topic":        &record.Topic,
		"action":       &record.Action,
		"user":         &record.User,
		"reason":       &record.Reason,
		"deniedAction": &record.DeniedAction,
		"deniedTopic":  &record.DeniedTopic,
	}

	seen := map[string]bool{}
	for dec.More() {
		key, err := readKey(dec)
		if err != nil {
			return record, err
		}
		// A key given twice has no single value.
		if seen[key] {
			return record, errNoForm
		}
		seen[key] = true
		field, needed := fields[key]

		tok, err := dec.Token()
		if err != nil {
			return record, err
		}
		switch value := tok.(type) {
		case string:
			if needed {
				if strings.IndexFunc(value, isControl) >= 0 {
					return record, errNoForm
				}
				*field = value
			}
		case nil:
			// null stands for "not given".
		case json.Delim:
			if needed {
				return record, errNoForm
			}
			if err := skipNested(dec); err != nil {
				return record, err
			}
		default:
			// A number or a boolean is not a value this check can compare.
			if needed {
				return record, errNoForm
			}
		}
	}
	if tok, err := dec.Token(); err != nil || tok != json.Delim('}') {
		return record, errNoForm
	}
	return record, nil
}

func isControl(r rune) bool { return r < 0x20 || r == 0x7f }

// skipValue reads one value and discards it.
func skipValue(dec *json.Decoder) error {
	tok, err := dec.Token()
	if err != nil {
		return err
	}
	if _, nested := tok.(json.Delim); nested {
		return skipNested(dec)
	}
	return nil
}

// skipNested discards the rest of an object or array whose opening delimiter
// has been read.
func skipNested(dec *json.Decoder) error {
	for depth := 1; depth > 0; {
		tok, err := dec.Token()
		if err != nil {
			return err
		}
		if delim, ok := tok.(json.Delim); ok {
			switch delim {
			case '{', '[':
				depth++
				if depth > maxNesting {
					return errNoForm
				}
			default:
				depth--
			}
		}
	}
	return nil
}

var recordTime = regexp.MustCompile(`^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z$`)

// parseRecordTime reads a record's timestamp: UTC, to the second or finer,
// and a date that exists. 3.1.2 writes nothing else; a timestamp in another
// form is not compared, because the shell reader could not compare it either.
func parseRecordTime(stamp string) (time.Time, bool) {
	if !recordTime.MatchString(stamp) {
		return time.Time{}, false
	}
	at, err := time.Parse(time.RFC3339Nano, stamp)
	if err != nil {
		return time.Time{}, false
	}
	return at, true
}
