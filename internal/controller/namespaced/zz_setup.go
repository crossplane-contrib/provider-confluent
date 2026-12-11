/*
Copyright 2022 Upbound Inc.
*/

package controller

import (
	ctrl "sigs.k8s.io/controller-runtime"

	"github.com/crossplane/upjet/v2/pkg/controller"

	apikey "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/apikey"
	certificateauthority "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/certificateauthority"
	certificatepool "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/certificatepool"
	cluster "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/cluster"
	clusterconfig "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/clusterconfig"
	environment "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/environment"
	identitypool "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/identitypool"
	identityprovider "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/identityprovider"
	kafkaacl "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/kafkaacl"
	kafkatopic "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/kafkatopic"
	rolebinding "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/rolebinding"
	schema "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/schema"
	serviceaccount "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/confluent/serviceaccount"
	providerconfig "github.com/crossplane-contrib/provider-confluent/internal/controller/namespaced/providerconfig"
)

// Setup creates all controllers with the supplied logger and adds them to
// the supplied manager.
func Setup(mgr ctrl.Manager, o controller.Options) error {
	for _, setup := range []func(ctrl.Manager, controller.Options) error{
		apikey.Setup,
		certificateauthority.Setup,
		certificatepool.Setup,
		cluster.Setup,
		clusterconfig.Setup,
		environment.Setup,
		identitypool.Setup,
		identityprovider.Setup,
		kafkaacl.Setup,
		kafkatopic.Setup,
		rolebinding.Setup,
		schema.Setup,
		serviceaccount.Setup,
		providerconfig.Setup,
	} {
		if err := setup(mgr, o); err != nil {
			return err
		}
	}
	return nil
}

// SetupGated creates all controllers with the supplied logger and adds them to
// the supplied manager gated.
func SetupGated(mgr ctrl.Manager, o controller.Options) error {
	for _, setup := range []func(ctrl.Manager, controller.Options) error{
		apikey.SetupGated,
		certificateauthority.SetupGated,
		certificatepool.SetupGated,
		cluster.SetupGated,
		clusterconfig.SetupGated,
		environment.SetupGated,
		identitypool.SetupGated,
		identityprovider.SetupGated,
		kafkaacl.SetupGated,
		kafkatopic.SetupGated,
		rolebinding.SetupGated,
		schema.SetupGated,
		serviceaccount.SetupGated,
		providerconfig.SetupGated,
	} {
		if err := setup(mgr, o); err != nil {
			return err
		}
	}
	return nil
}

// SetupWebhookWithManager registers conversion webhooks for all resource kinds in the group.
func SetupWebhookWithManager(mgr ctrl.Manager) error {
	for _, setup := range []func(ctrl.Manager) error{
		apikey.SetupWebhookWithManager,
		certificateauthority.SetupWebhookWithManager,
		certificatepool.SetupWebhookWithManager,
		cluster.SetupWebhookWithManager,
		clusterconfig.SetupWebhookWithManager,
		environment.SetupWebhookWithManager,
		identitypool.SetupWebhookWithManager,
		identityprovider.SetupWebhookWithManager,
		kafkaacl.SetupWebhookWithManager,
		kafkatopic.SetupWebhookWithManager,
		rolebinding.SetupWebhookWithManager,
		schema.SetupWebhookWithManager,
		serviceaccount.SetupWebhookWithManager,
		providerconfig.SetupWebhookWithManager,
	} {
		if err := setup(mgr); err != nil {
			return err
		}
	}
	return nil
}
