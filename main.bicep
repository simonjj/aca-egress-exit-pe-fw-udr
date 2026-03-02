// =============================================================================
// ACA Private Endpoint Egress Bypass — Full Reproduction
// =============================================================================
// Reproduces the reported scenario:
//   Customer VNet → ACA (internal) → UDR 0.0.0.0/0 → Azure Firewall → Internet
//   Then: add a Private Endpoint and check if egress still goes through the FW.
//
// Deploys:
//   1. VNet with subnets: ACA infra, PE, AzureFirewallSubnet
//   2. Azure Firewall + public IP (controlled egress path)
//   3. Route table with 0.0.0.0/0 → Firewall (UDR)
//   4. ACA environment (internal, Consumption + Dedicated-D4 profiles)
//   5. Two container apps that log their egress IP on startup
//   6. Optional: Private Endpoint + Private DNS Zone
// =============================================================================

@description('Location for all resources')
param location string = resourceGroup().location

@description('Base name prefix')
param baseName string = 'egress'

@description('Enable private endpoint for the ACA environment')
param enablePrivateEndpoint bool = false

@description('Change to force new container revisions (triggers egress re-test)')
param testRunId string = '1'

// Derived names
var vnetName = '${baseName}-vnet'
var acaSubnetName = 'aca-infra'
var peSubnetName = 'pe-subnet'
var fwSubnetName = 'AzureFirewallSubnet'
var environmentName = '${baseName}-env'
var appConsumptionName = '${baseName}-app-con'
var appDedicatedName = '${baseName}-app-ded'
var privateEndpointName = '${baseName}-pe'
var privateDnsZoneName = 'privatelink.${location}.azurecontainerapps.io'
var firewallName = '${baseName}-fw'
var firewallIpName = '${baseName}-fw-ip'
var routeTableName = '${baseName}-rt'

// Egress test: calls ipify.org and logs the outbound IP, then keeps container alive
var egressCmd = 'echo "=== EGRESS TEST (run: ${testRunId}) ==="; IP=$(wget -qO- https://api.ipify.org 2>/dev/null || echo FAILED); echo "EGRESS_IP=$IP"; echo "=== EGRESS TEST END ==="; nginx -g "daemon off;"'

// =============================================================================
// 1. Azure Firewall Public IP
// =============================================================================
resource fwPublicIp 'Microsoft.Network/publicIPAddresses@2024-03-01' = {
  name: firewallIpName
  location: location
  sku: {
    name: 'Standard'
  }
  properties: {
    publicIPAllocationMethod: 'Static'
  }
}

// =============================================================================
// 2. Route Table — 0.0.0.0/0 → Azure Firewall
//    Created before the VNet so we can associate it with the ACA subnet inline.
//    The route's nextHopIpAddress is set after the firewall is created (see below).
// =============================================================================
resource routeTable 'Microsoft.Network/routeTables@2024-03-01' = {
  name: routeTableName
  location: location
  properties: {
    disableBgpRoutePropagation: true
    routes: [
      {
        name: 'default-to-firewall'
        properties: {
          addressPrefix: '0.0.0.0/0'
          nextHopType: 'VirtualAppliance'
          // Azure Firewall always gets the 4th IP in its subnet (.4)
          nextHopIpAddress: '10.0.4.4'
        }
      }
    ]
  }
}

// =============================================================================
// 3. Virtual Network — 3 subnets
// =============================================================================
resource vnet 'Microsoft.Network/virtualNetworks@2024-03-01' = {
  name: vnetName
  location: location
  properties: {
    addressSpace: {
      addressPrefixes: [
        '10.0.0.0/16'
      ]
    }
    subnets: [
      {
        // ACA infrastructure — delegated, with UDR to firewall
        name: acaSubnetName
        properties: {
          addressPrefix: '10.0.0.0/23'
          routeTable: {
            id: routeTable.id
          }
          delegations: [
            {
              name: 'aca-delegation'
              properties: {
                serviceName: 'Microsoft.App/environments'
              }
            }
          ]
        }
      }
      {
        // Private endpoint subnet
        name: peSubnetName
        properties: {
          addressPrefix: '10.0.2.0/24'
        }
      }
      {
        // Azure Firewall (must be named exactly AzureFirewallSubnet)
        name: fwSubnetName
        properties: {
          addressPrefix: '10.0.4.0/26'
        }
      }
    ]
  }
}

// =============================================================================
// 4. Azure Firewall — allow-all outbound for egress testing
// =============================================================================
resource firewall 'Microsoft.Network/azureFirewalls@2024-03-01' = {
  name: firewallName
  location: location
  properties: {
    sku: {
      name: 'AZFW_VNet'
      tier: 'Standard'
    }
    ipConfigurations: [
      {
        name: 'fw-ipconfig'
        properties: {
          publicIPAddress: {
            id: fwPublicIp.id
          }
          subnet: {
            id: vnet.properties.subnets[2].id
          }
        }
      }
    ]
    networkRuleCollections: [
      {
        name: 'allow-all-outbound'
        properties: {
          priority: 100
          action: {
            type: 'Allow'
          }
          rules: [
            {
              name: 'allow-all'
              protocols: [
                'Any'
              ]
              sourceAddresses: [
                '10.0.0.0/16'
              ]
              destinationAddresses: [
                '*'
              ]
              destinationPorts: [
                '*'
              ]
            }
          ]
        }
      }
    ]
  }
}

// =============================================================================
// 5. ACA Environment — internal, both Consumption and Dedicated-D4 profiles
// =============================================================================
resource env 'Microsoft.App/managedEnvironments@2024-02-02-preview' = {
  name: environmentName
  location: location
  dependsOn: [
    firewall // ensure firewall is ready before ACA tries egress
  ]
  properties: {
    vnetConfiguration: {
      infrastructureSubnetId: vnet.properties.subnets[0].id
      internal: true
    }
    publicNetworkAccess: 'Disabled'
    workloadProfiles: [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
      {
        name: 'Dedicated-D4'
        workloadProfileType: 'D4'
        minimumCount: 1
        maximumCount: 3
      }
    ]
  }
}

// =============================================================================
// 6a. Container App — Consumption Profile
// =============================================================================
resource appConsumption 'Microsoft.App/containerApps@2024-02-02-preview' = {
  name: appConsumptionName
  location: location
  properties: {
    environmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      ingress: {
        external: true
        targetPort: 80
        transport: 'Auto'
      }
    }
    template: {
      scale: {
        minReplicas: 1
        maxReplicas: 1
      }
      containers: [
        {
          name: 'egress-test'
          image: 'nginx:alpine'
          command: [
            '/bin/sh'
            '-c'
          ]
          args: [
            egressCmd
          ]
          env: [
            {
              name: 'TEST_RUN_ID'
              value: testRunId
            }
          ]
          resources: {
            #disable-next-line BCP036
            cpu: '0.5'
            memory: '1Gi'
          }
        }
      ]
    }
  }
}

// =============================================================================
// 6b. Container App — Dedicated-D4 Profile
// =============================================================================
resource appDedicated 'Microsoft.App/containerApps@2024-02-02-preview' = {
  name: appDedicatedName
  location: location
  properties: {
    environmentId: env.id
    workloadProfileName: 'Dedicated-D4'
    configuration: {
      ingress: {
        external: true
        targetPort: 80
        transport: 'Auto'
      }
    }
    template: {
      scale: {
        minReplicas: 1
        maxReplicas: 1
      }
      containers: [
        {
          name: 'egress-test'
          image: 'nginx:alpine'
          command: [
            '/bin/sh'
            '-c'
          ]
          args: [
            egressCmd
          ]
          env: [
            {
              name: 'TEST_RUN_ID'
              value: testRunId
            }
          ]
          resources: {
            #disable-next-line BCP036
            cpu: '2'
            memory: '4Gi'
          }
        }
      ]
    }
  }
}

// =============================================================================
// 7. Private Endpoint (conditional)
// =============================================================================
resource pe 'Microsoft.Network/privateEndpoints@2024-03-01' = if (enablePrivateEndpoint) {
  name: privateEndpointName
  location: location
  properties: {
    subnet: {
      id: vnet.properties.subnets[1].id
    }
    privateLinkServiceConnections: [
      {
        name: '${environmentName}-pe-conn'
        properties: {
          privateLinkServiceId: env.id
          groupIds: [
            'managedEnvironments'
          ]
          privateLinkServiceConnectionState: {
            status: 'Approved'
            actionsRequired: 'None'
          }
        }
      }
    ]
  }
}

// =============================================================================
// 8. Private DNS Zone + VNet Link (conditional)
// =============================================================================
resource dnsZone 'Microsoft.Network/privateDnsZones@2024-06-01' = if (enablePrivateEndpoint) {
  name: privateDnsZoneName
  location: 'global'
}

resource dnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = if (enablePrivateEndpoint) {
  parent: dnsZone
  name: '${vnetName}-link'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: vnet.id
    }
  }
}

// =============================================================================
// Outputs
// =============================================================================
output firewallPublicIp string = fwPublicIp.properties.ipAddress
output firewallPrivateIp string = firewall.properties.ipConfigurations[0].properties.privateIPAddress
output environmentName string = env.name
output environmentDefaultDomain string = env.properties.defaultDomain
output environmentStaticIp string = env.properties.staticIp
output appConsumptionName string = appConsumption.name
output appDedicatedName string = appDedicated.name
output vnetName string = vnet.name
output privateDnsZoneName string = enablePrivateEndpoint ? dnsZone.name : ''
output privateEndpointIp string = enablePrivateEndpoint ? pe!.properties.customDnsConfigs[0].ipAddresses[0] : ''
