package clients

import (
	"net"
	"net/url"
	"strings"

	"github.com/crossplane/crossplane-runtime/v2/pkg/fieldpath"
	"github.com/crossplane/crossplane-runtime/v2/pkg/resource"
	"github.com/pkg/errors"
	"k8s.io/apimachinery/pkg/runtime"
)

// DefaultAllowedDomains are the domains Confluent Cloud serves its REST
// endpoints from: public, Private Link (private.confluent.cloud), global
// (glb.confluent.cloud), access points and Flink, and Confluent Cloud for
// Government (confluentgov.com).
var DefaultAllowedDomains = []string{"confluent.cloud", "confluentgov.com"}

// restEndpointPaths are the managed resource fields that hold a REST endpoint
// the Terraform provider sends requests to, such as on KafkaTopic, KafkaACL,
// Schema and ClusterConfig.
var restEndpointPaths = []string{"spec.forProvider.restEndpoint", "spec.initProvider.restEndpoint"}

// EndpointPolicy decides which REST endpoints the provider may send requests
// to. Whoever can write a managed resource or a ProviderConfig and its Secret,
// which with namespaced resources includes namespace users, can set these
// endpoints. Without a check the provider would send requests to any address
// it can reach (SSRF).
//
// The check covers the configured URL only. HTTP redirects are followed by the
// HTTP client of the Terraform provider, which cannot be configured from here.
// Since only hosts operated by Confluent are allowed, a redirect cannot be
// chosen by the user who set the endpoint.
type EndpointPolicy struct {
	// AllowOverride lets the credentials set "endpoint" for the Confluent
	// Cloud API and turns off the host check. Only for tests against a mock.
	AllowOverride bool
	// AllowedDomains are the domains REST endpoints may point to, the domain
	// itself and its subdomains.
	AllowedDomains []string
}

// NewEndpointPolicy returns a policy that allows the DefaultAllowedDomains and
// the given extra domains.
func NewEndpointPolicy(allowOverride bool, extraDomains []string) EndpointPolicy {
	p := EndpointPolicy{AllowOverride: allowOverride}
	for _, d := range append(append([]string{}, DefaultAllowedDomains...), extraDomains...) {
		if d = strings.TrimPrefix(normalizeHost(d), "."); d != "" {
			p.AllowedDomains = append(p.AllowedDomains, d)
		}
	}
	return p
}

// Check returns an error unless raw is an https URL whose host is one of the
// allowed domains or a subdomain of one. An empty raw is allowed.
func (p EndpointPolicy) Check(raw string) error {
	if raw == "" || p.AllowOverride {
		return nil
	}
	u, err := url.Parse(raw)
	if err != nil {
		return errors.Wrapf(err, "cannot parse REST endpoint %q", raw)
	}
	if u.Scheme != "https" {
		return errors.Errorf("REST endpoint %q must use https", raw)
	}
	if u.User != nil {
		return errors.Errorf("REST endpoint %q must not contain user information", raw)
	}
	host := normalizeHost(u.Hostname())
	if host == "" || net.ParseIP(host) != nil {
		return errors.Errorf("REST endpoint %q must use a host name, not an IP address", raw)
	}
	for _, d := range p.AllowedDomains {
		if host == d || strings.HasSuffix(host, "."+d) {
			return nil
		}
	}
	return errors.Errorf("REST endpoint %q is not allowed: its host must be in one of the domains %s; a cluster admin can allow more with the provider flag --allowed-endpoint-domains", raw, strings.Join(p.AllowedDomains, ", "))
}

// CheckManaged checks the REST endpoint fields of a managed resource.
func (p EndpointPolicy) CheckManaged(mg resource.Managed) error {
	if p.AllowOverride {
		return nil
	}
	obj, err := runtime.DefaultUnstructuredConverter.ToUnstructured(mg)
	if err != nil {
		return errors.Wrap(err, "cannot convert the managed resource to check its REST endpoint")
	}
	pv := fieldpath.Pave(obj)
	for _, path := range restEndpointPaths {
		v, err := pv.GetString(path)
		if fieldpath.IsNotFound(err) {
			continue
		}
		if err != nil {
			return errors.Wrapf(err, "cannot read %s", path)
		}
		if err := p.Check(v); err != nil {
			return errors.Wrap(err, path)
		}
	}
	return nil
}

func normalizeHost(h string) string {
	return strings.TrimSuffix(strings.ToLower(strings.TrimSpace(h)), ".")
}
