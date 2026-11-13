pragma circom 2.2.3;

template extern_c Ext() {
    signal input a;
    signal output o;
    o <== a * a;
}

component main = Ext();
