package kafka

import (
	"context"
	"fmt"
	"time"

	"github.com/sirupsen/logrus"
	"github.com/twmb/franz-go/pkg/kgo"
)

// Producer wraps a franz-go client for publishing messages to Kafka.
type Producer struct {
	client *kgo.Client
	log    *logrus.Logger
}

// NewProducer creates a new Kafka producer connected to the given brokers.
func NewProducer(brokers []string, log *logrus.Logger) (*Producer, error) {
	client, err := kgo.NewClient(
		kgo.SeedBrokers(brokers...),
		// The broker only auto-creates topics when the client's metadata
		// request asks for it; without this option a produce to a topic
		// that does not exist yet retries on UNKNOWN_TOPIC_OR_PARTITION
		// until the delivery timeout (exp11: 15-18 s stalls, no topic).
		kgo.AllowAutoTopicCreation(),
		// Bound how long a record may sit in retry before the client gives
		// up, so a dead broker costs background retries, not unbounded ones.
		kgo.RecordDeliveryTimeout(10*time.Second),
	)
	if err != nil {
		return nil, fmt.Errorf("failed to create Kafka producer: %w", err)
	}

	log.Infof("Kafka producer connected to brokers: %v", brokers)
	return &Producer{client: client, log: log}, nil
}

// Publish sends a message to the specified Kafka topic, fire-and-forget:
// it enqueues the record and returns immediately; delivery success or
// failure is logged from the produce callback. It must never block the
// request path (exp11: the previous ProduceSync with a background context
// stalled every PlaceOrder ~15-18 s while the broker was unreachable).
func (p *Producer) Publish(topic, key string, payload []byte) {
	rec := &kgo.Record{
		Topic: topic,
		Key:   []byte(key),
		Value: payload,
	}

	p.client.Produce(context.Background(), rec, func(r *kgo.Record, err error) {
		if err != nil {
			p.log.Warnf("kafka publish failed topic=%s key=%s: %v", r.Topic, string(r.Key), err)
			return
		}
		p.log.Debugf("message published to topic=%s partition=%d offset=%d", r.Topic, r.Partition, r.Offset)
	})
}

// Close shuts down the Kafka producer, flushing buffered records.
func (p *Producer) Close() {
	if p.client != nil {
		p.client.Close()
	}
}
