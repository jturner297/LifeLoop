import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient, GetCommand, UpdateCommand, QueryCommand } from '@aws-sdk/lib-dynamodb';

const ddb = DynamoDBDocumentClient.from(new DynamoDBClient({}));
const DEVICES = process.env.DEVICES_TABLE;
const MEMBERS = process.env.MEMBERS_TABLE;

const norm = (c) => String(c).trim().toUpperCase();
const inRange = (n, lo, hi) => Number.isFinite(n) && n >= lo && n <= hi;
const withId = (d) => ({ ...d, id: d.deviceID });

async function requireMember(groupCode, userID) {
  const { Item } = await ddb.send(
    new GetCommand({ TableName: MEMBERS, Key: { groupCode, userID } })
  );
  if (!Item) throw new Error('Not a member of this family');
  return Item;
}

async function linkDevice({ input }, userID) {
  const groupCode = norm(input.groupCode);
  const member = await requireMember(groupCode, userID);

  try {
    const { Attributes } = await ddb.send(new UpdateCommand({
      TableName: DEVICES,
      Key: { groupCode, deviceID: input.deviceID },
      UpdateExpression: 'SET displayName = :d, ownerName = :o, ownerID = :u',
      ConditionExpression: 'attribute_not_exists(ownerID) OR ownerID = :u',
      ExpressionAttributeValues: {
        ':d': input.displayName.trim().slice(0, 60),
        ':o': member.displayName,
        ':u': userID,
      },
      ReturnValues: 'ALL_NEW',
    }));
    return withId({
      bpm: 0, state: 0, latitude: 0, longitude: 0,
      isLocationShared: false, isOnline: false,
      ...Attributes,
    });
  } catch (e) {
    if (e.name === 'ConditionalCheckFailedException') {
      throw new Error('This device is linked to another account');
    }
    throw e;
  }
}

async function uploadFamilyTelemetry({ input }, userID) {
  const groupCode = norm(input.groupCode);
  await requireMember(groupCode, userID);

  if (!inRange(input.bpm, 0, 300)) throw new Error('Invalid bpm');
  if (!Number.isInteger(input.state) || input.state < 0 || input.state > 10) throw new Error('Invalid state');
  if (!inRange(input.latitude, -90, 90) || !inRange(input.longitude, -180, 180)) throw new Error('Invalid location');

  try {
    const { Attributes } = await ddb.send(new UpdateCommand({
      TableName: DEVICES,
      Key: { groupCode, deviceID: input.deviceID },
      UpdateExpression:
        'SET displayName = :d, bpm = :b, #st = :s, latitude = :la, longitude = :lo, ' +
        'isLocationShared = :sh, isOnline = :on, lastUpdated = :lu',
      ConditionExpression: 'attribute_exists(deviceID) AND ownerID = :u',
      ExpressionAttributeNames: { '#st': 'state' },
      ExpressionAttributeValues: {
        ':d': input.displayName.trim().slice(0, 60),
        ':b': input.bpm,
        ':s': input.state,
        ':la': input.latitude,
        ':lo': input.longitude,
        ':sh': input.isLocationShared,
        ':on': input.isOnline,
        ':lu': input.lastUpdated ?? new Date().toISOString(),
        ':u': userID,
      },
      ReturnValues: 'ALL_NEW',
    }));
    return withId(Attributes);
  } catch (e) {
    if (e.name === 'ConditionalCheckFailedException') {
      throw new Error('Device is not linked to your account. Call linkDevice first.');
    }
    throw e;
  }
}

async function familyDevices({ groupCode }, userID) {
  const code = norm(groupCode);
  await requireMember(code, userID);

  const { Items = [] } = await ddb.send(new QueryCommand({
    TableName: DEVICES,
    KeyConditionExpression: 'groupCode = :g',
    ExpressionAttributeValues: { ':g': code },
  }));

  return Items.map((d) => {
    const mine = d.ownerID === userID;
    const visible = mine || d.isLocationShared === true;
    return withId({
      ...d,
      displayName: d.displayName ?? 'Unknown',
      ownerName: d.ownerName ?? d.displayName ?? 'Unknown',
      bpm: d.bpm ?? 0,
      state: d.state ?? 0,
      latitude: visible ? (d.latitude ?? 0) : 0,
      longitude: visible ? (d.longitude ?? 0) : 0,
      isLocationShared: d.isLocationShared ?? false,
      isOnline: d.isOnline ?? false,
    });
  });
}

const handlers = { linkDevice, uploadFamilyTelemetry, familyDevices };

export const handler = async (event) => {
  const userID = event.identity?.sub;
  if (!userID) throw new Error('Not signed in');
  const fn = handlers[event.field];
  if (!fn) throw new Error(`Unknown field: ${event.field}`);
  return fn(event.arguments, userID);
};