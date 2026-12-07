#!/usr/bin/env bash
# Prints the XRD and the Composition of the campaign for one scope: gen.sh cluster|namespaced
# One XR creates an Environment, a ServiceAccount, a RoleBinding that finds the ServiceAccount with
# principalSelector.matchControllerRef and an APIKey that finds it with owner.idSelector.matchControllerRef.
# The RoleBinding gets the CRN of the Environment as soon as the Environment has its id (Required patch).
set -euo pipefail
S=${1:?cluster or namespaced}
if [ "$S" = namespaced ]; then
  SCOPE=Namespaced; KIND=CampaignStack; PLURAL=campaignstacks
  API=confluent.m.crossplane.io; PC='providerConfigRef: {kind: ProviderConfig, name: campaign}'
  SECRET='writeConnectionSecretToRef: {name: PLACEHOLDER}'
else
  SCOPE=Cluster; KIND=ClusterCampaignStack; PLURAL=clustercampaignstacks
  API=confluent.crossplane.io; PC='providerConfigRef: {name: default}'
  SECRET='writeConnectionSecretToRef: {namespace: crossplane-system, name: PLACEHOLDER}'
fi
cat <<YAML
apiVersion: apiextensions.crossplane.io/v2
kind: CompositeResourceDefinition
metadata:
  name: $PLURAL.campaign.pc.example.org
spec:
  scope: $SCOPE
  group: campaign.pc.example.org
  names: {kind: $KIND, plural: $PLURAL}
  versions:
    - name: v1alpha1
      served: true
      referenceable: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                organizationId: {type: string}
              required: [organizationId]
            status:
              type: object
              properties:
                environmentId: {type: string}
                serviceAccountId: {type: string}
---
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: $PLURAL.campaign.pc.example.org
spec:
  compositeTypeRef: {apiVersion: campaign.pc.example.org/v1alpha1, kind: $KIND}
  mode: Pipeline
  pipeline:
    - step: resources
      functionRef: {name: function-patch-and-transform}
      input:
        apiVersion: pt.fn.crossplane.io/v1beta1
        kind: Resources
        resources:
          - name: environment
            base:
              apiVersion: $API/v1alpha1
              kind: Environment
              metadata: {labels: {pc-campaign: "true"}}
              spec:
                $PC
                forProvider:
                  streamGovernance: [{package: ESSENTIALS}]
            patches:
              - type: FromCompositeFieldPath
                fromFieldPath: metadata.name
                toFieldPath: spec.forProvider.displayName
                transforms: [{type: string, string: {type: Format, fmt: "%s-env"}}]
              - type: ToCompositeFieldPath
                fromFieldPath: metadata.annotations[crossplane.io/external-name]
                toFieldPath: status.environmentId
          - name: serviceaccount
            base:
              apiVersion: $API/v1alpha1
              kind: ServiceAccount
              metadata: {labels: {pc-campaign: "true"}}
              spec:
                $PC
                forProvider: {description: Service Account of the XR test}
            patches:
              - type: FromCompositeFieldPath
                fromFieldPath: metadata.name
                toFieldPath: spec.forProvider.displayName
                transforms: [{type: string, string: {type: Format, fmt: "%s-sa"}}]
              - type: ToCompositeFieldPath
                fromFieldPath: metadata.annotations[crossplane.io/external-name]
                toFieldPath: status.serviceAccountId
          - name: rolebinding
            base:
              apiVersion: $API/v1alpha1
              kind: RoleBinding
              metadata: {labels: {pc-campaign: "true"}}
              spec:
                $PC
                forProvider:
                  roleName: EnvironmentAdmin
                  principalSelector: {matchControllerRef: true}
            patches:
              - type: CombineFromComposite
                combine:
                  variables: [{fromFieldPath: spec.organizationId}, {fromFieldPath: status.environmentId}]
                  strategy: string
                  string: {fmt: "crn://confluent.cloud/organization=%s/environment=%s"}
                toFieldPath: spec.forProvider.crnPattern
                policy: {fromFieldPath: Required}
          - name: apikey
            base:
              apiVersion: $API/v1alpha1
              kind: APIKey
              metadata: {labels: {pc-campaign: "true"}}
              spec:
                $PC
                $SECRET
                forProvider:
                  description: Cloud API key of the XR test
                  owner:
                    - apiVersion: iam/v2
                      kind: ServiceAccount
                      idSelector: {matchControllerRef: true}
            patches:
              - type: FromCompositeFieldPath
                fromFieldPath: metadata.name
                toFieldPath: spec.forProvider.displayName
                transforms: [{type: string, string: {type: Format, fmt: "%s-key"}}]
              - type: FromCompositeFieldPath
                fromFieldPath: metadata.name
                toFieldPath: spec.writeConnectionSecretToRef.name
                transforms: [{type: string, string: {type: Format, fmt: "%s-key"}}]
YAML
