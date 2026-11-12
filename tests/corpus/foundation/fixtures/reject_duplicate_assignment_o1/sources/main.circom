pragma circom 2.2.3;

template RejectDuplicateAssignment() {
    signal input a;
    signal input b;
    signal output o;
    o <== a;
    o <== b;
}

component main = RejectDuplicateAssignment();
