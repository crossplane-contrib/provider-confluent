package clients

import (
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	namespacedv1alpha1 "github.com/crossplane-contrib/provider-confluent/apis/namespaced/confluent/v1alpha1"
)

func TestEndpointPolicyCheck(t *testing.T) {
	p := NewEndpointPolicy(false, []string{"Proxy.Example.ORG", "", ".dotted.example"})

	allowed := []string{
		"",
		"https://pkc-00000.us-central1.gcp.confluent.cloud:443",
		"https://pkc-00000.us-central1.gcp.confluent.cloud",
		"https://lkc-s1232-00000.us-central1.gcp.private.confluent.cloud:443",
		"https://lkc-00000-00000.us-central1.gcp.glb.confluent.cloud:443",
		"https://ap123abc.us-west-2.aws.accesspoint.confluent.cloud",
		"https://psrc-00000.us-central1.gcp.confluent.cloud",
		"https://flink.us-east-1.aws.confluent.cloud",
		"https://pkc-abc12.us-gov-west-1.aws.confluentgov.com:443",
		"https://PKC-00000.US-CENTRAL1.GCP.CONFLUENT.CLOUD:443",
		"https://pkc-00000.us-central1.gcp.confluent.cloud.:443",
		"https://kafka.proxy.example.org",
		"https://proxy.example.org",
		"https://a.dotted.example",
	}
	for _, u := range allowed {
		if err := p.Check(u); err != nil {
			t.Errorf("Check(%q) = %v, want allowed", u, err)
		}
	}

	rejected := []string{
		"http://pkc-00000.us-central1.gcp.confluent.cloud:443",
		"https://127.0.0.1:18081",
		"https://[::1]:443",
		"https://169.254.169.254/latest/meta-data",
		"https://x.confluent.cloud@127.0.0.1:18081",
		"https://user:pass@pkc-00000.us-central1.gcp.confluent.cloud",
		"https://pkc.confluent.cloud%2e%2e@127.0.0.1",
		"https://127.0.0.1:18081/#.confluent.cloud",
		"https://127.0.0.1:18081?.confluent.cloud",
		"https://127.0.0.1:18081/..;/.confluent.cloud",
		"https://evilconfluent.cloud",
		"https://confluent.cloud.evil.example",
		"https://kubernetes.default.svc",
		"file:///etc/passwd",
		"unix:///var/run/docker.sock",
		"pkc-00000.us-central1.gcp.confluent.cloud:443",
		"://bad",
	}
	for _, u := range rejected {
		if err := p.Check(u); err == nil {
			t.Errorf("Check(%q) = nil, want rejected", u)
		}
	}

	if err := NewEndpointPolicy(true, nil).Check("http://127.0.0.1:18999"); err != nil {
		t.Errorf("the endpoint override must turn the check off: %v", err)
	}
}

func TestEndpointPolicyCheckManaged(t *testing.T) {
	p := NewEndpointPolicy(false, nil)
	topic := func(forProvider, initProvider string) *namespacedv1alpha1.KafkaTopic {
		tp := &namespacedv1alpha1.KafkaTopic{ObjectMeta: metav1.ObjectMeta{Name: "t", Namespace: "ns"}}
		if forProvider != "" {
			tp.Spec.ForProvider.RestEndpoint = &forProvider
		}
		if initProvider != "" {
			tp.Spec.InitProvider.RestEndpoint = &initProvider
		}
		return tp
	}
	ok := "https://pkc-00000.us-central1.gcp.confluent.cloud:443"
	bad := "http://127.0.0.1:18081"

	cases := map[string]struct {
		mg      *namespacedv1alpha1.KafkaTopic
		wantErr bool
	}{
		"NoEndpoint":      {mg: topic("", "")},
		"AllowedEndpoint": {mg: topic(ok, ok)},
		"BadForProvider":  {mg: topic(bad, ""), wantErr: true},
		"BadInitProvider": {mg: topic(ok, bad), wantErr: true},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			err := p.CheckManaged(tc.mg)
			if (err != nil) != tc.wantErr {
				t.Errorf("CheckManaged() = %v, wantErr %v", err, tc.wantErr)
			}
		})
	}
	if err := NewEndpointPolicy(true, nil).CheckManaged(topic(bad, bad)); err != nil {
		t.Errorf("the endpoint override must turn the check off: %v", err)
	}
}

func TestProviderConfigurationKafkaRESTEndpoint(t *testing.T) {
	p := NewEndpointPolicy(false, nil)
	if _, err := providerConfiguration(map[string]string{kafkaRESTEndpoint: "http://127.0.0.1:18081"}, p); err == nil {
		t.Error("a kafka_rest_endpoint outside the allowed domains must be rejected")
	}
	ok := "https://pkc-00000.us-central1.gcp.confluent.cloud:443"
	conf, err := providerConfiguration(map[string]string{kafkaRESTEndpoint: ok}, p)
	if err != nil || conf[kafkaRESTEndpoint] != ok {
		t.Errorf("an allowed kafka_rest_endpoint must pass through: conf=%v err=%v", conf[kafkaRESTEndpoint], err)
	}
}
