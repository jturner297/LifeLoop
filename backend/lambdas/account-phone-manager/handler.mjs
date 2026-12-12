// Transport-independent handler so authorization and validation can be tested
// without AWS credentials. Only the AppSync Lambda data source may invoke it.
export function createHandler({ save, load, now = () => new Date().toISOString() }) {
    return async event => {
        const userID = event?.identity?.sub;
        if (typeof userID !== 'string' || !userID.trim()) throw new Error('Not signed in');

        switch (event.field) {
        case 'saveMyPhoneNumber': {
            const input = event.arguments?.phoneNumber;
            if (typeof input !== 'string' || input.length > 64) throw new Error('Invalid phone number');
            const phoneNumber = input.trim().replace(/[\s().-]/g, '');
            if (!/^\+[1-9][0-9]{7,14}$/.test(phoneNumber) ||
                (phoneNumber.startsWith('+1') && phoneNumber.length !== 12)) {
                throw new Error('Enter a complete international phone number, such as +12025550123');
            }
            // Never accept identity, verification status, or timestamps from input.
            const record = { userID, phoneNumber, updatedAt: now(), verificationStatus: 'SELF_REPORTED' };
            await save(record);
            return record;
        }
        case 'myPhoneNumber': {
            const record = await load(userID);
            if (!record) return null;
            if (record.userID !== userID) throw new Error('Account identity mismatch');
            return {
                userID: record.userID, phoneNumber: record.phoneNumber,
                updatedAt: record.updatedAt, verificationStatus: record.verificationStatus,
            };
        }
        default:
            throw new Error('Unknown phone operation');
        }
    };
}
