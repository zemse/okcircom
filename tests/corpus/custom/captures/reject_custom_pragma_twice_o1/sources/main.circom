pragma custom_templates;
pragma circom 2.2.3;
pragma custom_templates;

// P1013: the custom templates pragma twice.
template custom G() {
    signal input a;
    signal output o;
    o <-- a;
}

component main = G();
