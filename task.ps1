$location = "denmarkeast" # any region that is available in your Azure subscription
$resourceGroupName = "mate-azure-task-18"

$virtualNetworkName = "todoapp"
$vnetAddressPrefix = "10.20.30.0/24"
$webSubnetName = "webservers"
$webSubnetIpRange = "10.20.30.0/26"
$mngSubnetName = "management"
$mngSubnetIpRange = "10.20.30.128/26"

$sshKeyName = "linuxboxsshkey"
$sshKeyPublicKey = Get-Content "~/.ssh/id_rsa.pub"

$vmImage = "Ubuntu2204"
$vmSize = "Standard_B1s"
$webVmName = "webserver"
$jumpboxVmName = "jumpbox"
$dnsLabel = "matetask" + (Get-Random -Count 1)

# VM admin credentials (SSH key is used for login; the password is random and not stored)
$vmUser = "azureuser"
$vmPassword = ConvertTo-SecureString ([guid]::NewGuid().ToString() + "Aa1!") -AsPlainText -Force
$vmCredential = New-Object System.Management.Automation.PSCredential ($vmUser, $vmPassword)

$privateDnsZoneName = "or.nottodo"

$lbName = "loadbalancer"
$lbIpAddress = "10.20.30.62"


Write-Host "Creating a resource group $resourceGroupName ..."
New-AzResourceGroup -Name $resourceGroupName -Location $location

Write-Host "Creating web network security group..."
$webHttpRule = New-AzNetworkSecurityRuleConfig -Name "web" -Description "Allow HTTP" `
   -Access Allow -Protocol Tcp -Direction Inbound -Priority 100 -SourceAddressPrefix `
   Internet -SourcePortRange * -DestinationAddressPrefix * -DestinationPortRange 80,443
$webNsg = New-AzNetworkSecurityGroup -ResourceGroupName $resourceGroupName -Location $location -Name `
   $webSubnetName -SecurityRules $webHttpRule

Write-Host "Creating mngSubnet network security group..."
$mngSshRule = New-AzNetworkSecurityRuleConfig -Name "ssh" -Description "Allow SSH" `
   -Access Allow -Protocol Tcp -Direction Inbound -Priority 100 -SourceAddressPrefix `
   Internet -SourcePortRange * -DestinationAddressPrefix * -DestinationPortRange 22
$mngNsg = New-AzNetworkSecurityGroup -ResourceGroupName $resourceGroupName -Location $location -Name `
   $mngSubnetName -SecurityRules $mngSshRule

Write-Host "Creating a virtual network ..."
$webSubnet = New-AzVirtualNetworkSubnetConfig -Name $webSubnetName -AddressPrefix $webSubnetIpRange -NetworkSecurityGroup $webNsg -DefaultOutboundAccess $true
$mngSubnet = New-AzVirtualNetworkSubnetConfig -Name $mngSubnetName -AddressPrefix $mngSubnetIpRange -NetworkSecurityGroup $mngNsg -DefaultOutboundAccess $true
$virtualNetwork = New-AzVirtualNetwork -Name $virtualNetworkName -ResourceGroupName $resourceGroupName -Location $location -AddressPrefix $vnetAddressPrefix -Subnet $webSubnet,$mngSubnet

Write-Host "Creating a SSH key resource ..."
New-AzSshKey -Name $sshKeyName -ResourceGroupName $resourceGroupName -PublicKey $sshKeyPublicKey

Write-Host "Creating a web server VM ..."

for (($zone = 1); ($zone -le 2); ($zone++) ) {
   $vmName = "$webVmName-$zone"
   New-AzVm `
   -ResourceGroupName $resourceGroupName `
   -Name $vmName `
   -Location $location `
   -image $vmImage `
   -size $vmSize `
   -SubnetName $webSubnetName `
   -VirtualNetworkName $virtualNetworkName `
   -SshKeyName $sshKeyName `
   -Credential $vmCredential

   # Dedicated rules for the app backend port 8080 on the web VM's NIC NSG:
   # only VNet clients (load-balanced traffic keeps the client's VNet source IP)
   # and Azure Load Balancer health probes are allowed - not the Internet.
   $vmNsg = Get-AzNetworkSecurityGroup -ResourceGroupName $resourceGroupName -Name $vmName
   $vmNsg | Add-AzNetworkSecurityRuleConfig -Name "app-8080-vnet" `
      -Description "Allow app port 8080 from VNet clients (via load balancer)" `
      -Access Allow -Protocol Tcp -Direction Inbound -Priority 900 `
      -SourceAddressPrefix VirtualNetwork -SourcePortRange * `
      -DestinationAddressPrefix * -DestinationPortRange 8080 | Out-Null
   $vmNsg | Add-AzNetworkSecurityRuleConfig -Name "app-8080-lb-probe" `
      -Description "Allow load balancer health probes on port 8080" `
      -Access Allow -Protocol Tcp -Direction Inbound -Priority 910 `
      -SourceAddressPrefix AzureLoadBalancer -SourcePortRange * `
      -DestinationAddressPrefix * -DestinationPortRange 8080 | Out-Null
   $vmNsg | Set-AzNetworkSecurityGroup

   $Params = @{
      ResourceGroupName  = $resourceGroupName
      VMName             = $vmName
      Name               = 'CustomScript'
      Publisher          = 'Microsoft.Azure.Extensions'
      ExtensionType      = 'CustomScript'
      TypeHandlerVersion = '2.1'
      Settings          = @{fileUris = @('https://raw.githubusercontent.com/mate-academy/azure_task_18_configure_load_balancing/main/install-app.sh'); commandToExecute = './install-app.sh'}
   }
   Set-AzVMExtension @Params
}

Write-Host "Creating a public IP ..."
$publicIP = New-AzPublicIpAddress -Name $jumpboxVmName -ResourceGroupName $resourceGroupName -Location $location -Sku Standard -AllocationMethod Static -DomainNameLabel $dnsLabel
Write-Host "Creating a management VM ..."
New-AzVm `
-ResourceGroupName $resourceGroupName `
-Name $jumpboxVmName `
-Location $location `
-image $vmImage `
-size $vmSize `
-SubnetName $mngSubnetName `
-VirtualNetworkName $virtualNetworkName `
-SshKeyName $sshKeyName `
-Credential $vmCredential `
-PublicIpAddressName $jumpboxVmName


Write-Host "Creating a private DNS zone ..."
$Zone = New-AzPrivateDnsZone -Name $privateDnsZoneName -ResourceGroupName $resourceGroupName 
$Link = New-AzPrivateDnsVirtualNetworkLink -ZoneName $privateDnsZoneName -ResourceGroupName $resourceGroupName -Name $Zone.Name -VirtualNetworkId $virtualNetwork.Id -EnableRegistration


Write-Host "Creating an A DNS record ..."
$Records = @()
$Records += New-AzPrivateDnsRecordConfig -IPv4Address $lbIpAddress
New-AzPrivateDnsRecordSet -Name "todo" -RecordType A -ResourceGroupName $resourceGroupName -TTL 1800 -ZoneName $privateDnsZoneName -PrivateDnsRecords $Records

# Prepare variables, required for creation and configuration of load balancer - 
# you will need them to setup a load balancer 
$webSubnetId = (Get-AzVirtualNetworkSubnetConfig -Name $webSubnetName -VirtualNetwork $virtualNetwork).Id

# Write your code here -> 
Write-Host "Creating a load balancer ..."

$feip = New-AzLoadBalancerFrontendIpConfig -Name "frontend" -PrivateIpAddress $lbIpAddress -SubnetId $webSubnetId

$bepool = New-AzLoadBalancerBackendAddressPoolConfig -Name "backendpool"

$probe = New-AzLoadBalancerProbeConfig -Name "healthprobe" -Protocol Tcp -Port 8080 -IntervalInSeconds 5 -ProbeCount 2

$rule = New-AzLoadBalancerRuleConfig -Name "httprule" -Protocol Tcp `
   -FrontendPort 80 -BackendPort 8080 `
   -FrontendIpConfiguration $feip -BackendAddressPool $bepool -Probe $probe `
   -IdleTimeoutInMinutes 15

$lb = New-AzLoadBalancer -ResourceGroupName $resourceGroupName -Name $lbName -Location $location -Sku Standard `
   -FrontendIpConfiguration $feip -BackendAddressPool $bepool -Probe $probe -LoadBalancingRule $rule

# Use the backend pool object from the created load balancer (it has a valid resource Id)
$bepool = Get-AzLoadBalancerBackendAddressPoolConfig -LoadBalancer $lb -Name "backendpool"

Write-Host "Adding VMs to the backend pool"
$vms = Get-AzVm -ResourceGroupName $resourceGroupName | Where-Object {$_.Name.StartsWith($webVmName)}
foreach ($vm in $vms) {
   $nic = Get-AzNetworkInterface -ResourceGroupName $resourceGroupName | Where-Object {$_.Id -eq $vm.NetworkProfile.NetworkInterfaces.Id}
   $ipCfg = $nic.IpConfigurations | Where-Object {$_.Primary}
   $ipCfg.LoadBalancerBackendAddressPools.Add($bepool)
   Set-AzNetworkInterface -NetworkInterface $nic
}
