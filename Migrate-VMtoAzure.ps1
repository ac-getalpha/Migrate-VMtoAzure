<#
Simple script (ha!) to migrate a Hyper-V virtual machine disk to Azure.
Disk must be in VHD format, VHDX not supported.
Bitlocker must be disabled on the VM prior to migration.
Requires PowerShell 7 and the Az modules. Run Connect-AzAccount first.
The virtual network and subnet must already exist in the target region.

For Linux VMs, use -linuxVM.
For Generation 1 VMs, use -hyperVGeneration V1 and pick a -vmSize that supports Generation 1.
The default size (Dasv6 series) only supports Generation 2 and needs an OS with NVMe support.
#>

#Requires -Version 7.0
#Requires -Modules Az.Accounts, Az.Resources, Az.Storage, Az.Compute, Az.Network

param(
    [Parameter(Mandatory = $true)]
    [string]$SubscriptionName,

    [Parameter(Mandatory = $false)]
    [string]$location = "CanadaCentral",

    [Parameter(Mandatory = $true)]
    [string]$resourceGroupName,

    [Parameter(Mandatory = $true)]
    [string]$storageAccountName,

    [Parameter(Mandatory = $true)]
    [string]$vhdFilePath,

    [Parameter(Mandatory = $true)]
    [string]$vmName,

    [Parameter(Mandatory = $false)]
    [string]$vmSize = "Standard_D4as_v6",

    [Parameter(Mandatory = $true)]
    [string]$NetworkName,

    [Parameter(Mandatory = $true)]
    [string]$subnetName,

    [Parameter(Mandatory = $false)]
    [switch]$linuxVM,

    [Parameter(Mandatory = $false)]
    [ValidateSet("V1", "V2")]
    [string]$hyperVGeneration = "V2"
)

#Stop on any error, so later steps don't run after a failed one
$ErrorActionPreference = "Stop"

#Check the VHD exists locally, set variables based on file name.
IF(Test-Path -Path $vhdFilePath){
$blobName = (Split-Path -Path $vhdFilePath -Leaf).ToLower()
$containerName = ((Split-Path -Path $vhdFilePath -LeafBase) + "container").ToLower()
$diskname = ((Split-Path -Path $vhdFilePath -LeafBase) + "os").ToLower()
}ELSE{
throw "VHD file not found: $vhdFilePath"
}

#Set the OS type for the disk
IF($linuxVM){ $osType = "Linux" }ELSE{ $osType = "Windows" }

#generate a network interface name based on the VM name
$vmNIC = $vmName + "_NIC"

#Connect to the Azure Subscription
#Connect-AzAccount

#Set the context to the subscription name
Set-AzContext -Subscription $SubscriptionName

#Check the network and subnet exist before creating or uploading anything
$subnet = Get-AzVirtualNetwork -Name $NetworkName | Get-AzVirtualNetworkSubnetConfig -Name $subnetName
IF(-not $subnet){
throw "Subnet '$subnetName' not found in virtual network '$NetworkName'."
}

#Create a Resource Group to host this VM and objects related, reuse it if it exists
IF(-not (Get-AzResourceGroup -Name $resourceGroupName -ErrorAction SilentlyContinue)){
New-AzResourceGroup -Name $resourceGroupName -Location $location
}

#Create a Storage Account in Azure, reuse it if it exists
IF(-not (Get-AzStorageAccount -ResourceGroupName $resourceGroupName -Name $storageAccountName -ErrorAction SilentlyContinue)){
New-AzStorageAccount -ResourceGroupName $resourceGroupName -Name $storageAccountName -Location $location -Kind StorageV2 -SkuName Standard_LRS -AccessTier Hot
Start-Sleep -Seconds 10
}

#Upload the VHD file to the storage account
$context = New-AzStorageContext -StorageAccountName $storageAccountName -StorageAccountKey (Get-AzStorageAccountKey -ResourceGroupName $resourceGroupName -AccountName $storageAccountName).Value[0]
IF(-not (Get-AzStorageContainer -Name $containerName -Context $context -ErrorAction SilentlyContinue)){
New-AzStorageContainer -Name $containerName -Context $context
}
Set-AzStorageBlobContent -File $vhdFilePath -Container $containerName -Blob $blobName -Context $context -BlobType Page
$sourceURI = "https://" + $storageAccountName + ".blob.core.windows.net/" + $containerName + "/" + $blobName
Start-Sleep -Seconds 10

#Create an Azure Virtual Disk from the uploaded file
$diskConfig = New-AzDiskConfig -AccountType StandardSSD_LRS -Location $location -CreateOption Import -SourceUri $sourceURI  -StorageAccountId (Get-AzStorageAccount -ResourceGroupName $resourceGroupName -Name $storageAccountName).Id -HyperVGeneration $hyperVGeneration -OsType $osType
New-AzDisk -ResourceGroupName $resourceGroupName -DiskName $diskname -Disk $diskConfig
Start-Sleep -Seconds 10

#Create a network interface and network security group for the virtual machine
    $nsgName = $vmName + "nsg"
    $nsgObject = New-AzNetworkSecurityGroup -Name $nsgName -ResourceGroupName $resourceGroupName -Location $location
    $ipConfig = New-AzNetworkInterfaceIpConfig -Name "IPConfig" -Subnet $subnet -Primary
    $vNic = New-AzNetworkInterface -Name $vmNIC -ResourceGroupName $resourceGroupName -Location $location -NetworkSecurityGroup $nsgObject -IpConfiguration $Ipconfig

#Create the virtual machine
IF($linuxVM){
    $vmConfig = New-AzVMConfig -VMName $vmName -VMSize $vmSize | Add-AzVMNetworkInterface -Id $vNic.Id | Set-AzVMBootDiagnostic -Disable
    $vmConfig = Set-AzVMOSDisk -Linux -VM $vmConfig -CreateOption Attach -ManagedDiskId (Get-AzDisk -ResourceGroupName $resourceGroupName -DiskName $diskname).Id
    New-AzVM -ResourceGroupName $resourceGroupName -Location $location -VM $vmConfig
}ELSE{
    $vmConfig = New-AzVMConfig -VMName $vmName -VMSize $vmSize | Add-AzVMNetworkInterface -Id $vNic.Id | Set-AzVMBootDiagnostic -Disable
    $vmConfig = Set-AzVMOSDisk -Windows -VM $vmConfig -CreateOption Attach -ManagedDiskId (Get-AzDisk -ResourceGroupName $resourceGroupName -DiskName $diskname).Id
    New-AzVM -ResourceGroupName $resourceGroupName -Location $location -VM $vmConfig
}
